import Foundation
import Photos
import PhotosCore
import SQLite3
import SQLiteTestSupport
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import UploadCore

/// Fake time: `now` only advances when the runner sleeps, so backoff scheduling is fully
/// deterministic and instant.
final class BackupTestClock: BackupSchedulerClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var _sleeps: [TimeInterval] = []

    init(start: Date = Date(timeIntervalSince1970: 1_720_000_000)) {
        current = start
    }

    var now: Date { lock.withLock { current } }
    var sleeps: [TimeInterval] { lock.withLock { _sleeps } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }

    func sleep(for seconds: TimeInterval) async throws {
        lock.withLock {
            _sleeps.append(seconds)
            current = current.addingTimeInterval(max(0, seconds))
        }
        await Task.yield()
    }
}

/// Holds scheduler sleeps until the test releases them, so an insert must wake the runner itself.
final class HeldBackupSleepClock: BackupSchedulerClock, @unchecked Sendable {
    private let clock: BackupTestClock
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    init(clock: BackupTestClock) { self.clock = clock }

    var isWaiting: Bool { lock.withLock { !waiters.isEmpty } }

    func sleep(for seconds: TimeInterval) async throws {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock {
                if released { return true }
                waiters.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
        try Task.checkCancellation()
        clock.advance(by: seconds)
    }

    func releaseAll() {
        let pending = lock.withLock {
            released = true
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        for waiter in pending { waiter.resume() }
    }
}

/// The first scheduler wait passes at once. The second releases the held upload and lasts until the runner cancels it,
/// so the number of waits does not depend on how fast that upload is.
private final class ReleaseUploadOnSecondWaitClock: BackupSchedulerClock, @unchecked Sendable {
    private let clock: BackupTestClock
    private let uploader: HeldTransferUploader
    private let lock = NSLock()
    private var _waits: [TimeInterval] = []

    init(clock: BackupTestClock, uploader: HeldTransferUploader) {
        self.clock = clock
        self.uploader = uploader
    }

    var waits: [TimeInterval] { lock.withLock { _waits } }

    func sleep(for seconds: TimeInterval) async throws {
        let count = lock.withLock {
            _waits.append(seconds)
            return _waits.count
        }
        if count == 1 { return try await clock.sleep(for: seconds) }
        uploader.releaseAll()
        let (cancelled, continuation) = AsyncStream.makeStream(of: Never.self)
        for await _ in cancelled {}
        continuation.finish()
    }
}

/// Records the tags that backup adds to existing photos; can fail every call.
final class SpyTagAdder: PhotoTagAdding, @unchecked Sendable {
    private let lock = NSLock()
    private let failing: Bool
    private var _calls: [(tags: [Int], uid: PhotoUID)] = []

    init(failing: Bool = false) {
        self.failing = failing
    }

    var calls: [(tags: [Int], uid: PhotoUID)] { lock.withLock { _calls } }

    func addTags(_ tags: [Int], to uid: PhotoUID) async throws {
        lock.withLock { _calls.append((tags, uid)) }
        if failing { throw UploadError.backend("tag update rejected") }
    }
}

/// Scripted `BackupResourceResolving`: per-source behavior, resolve counting.
final class ScriptedBackupResolver: BackupResourceResolving, @unchecked Sendable {
    enum Behavior {
        case standard
        case missing
        /// Throw `error` for the first `times` resolves, then behave like `.standard`.
        case transientFailure(times: Int)
        /// Throw `BackupTempFileError.diskBudgetExceeded` for the first `times` resolves, then
        /// behave like `.standard`. Models a device low on space while a pass runs.
        case diskPressure(times: Int)
        /// Throw `UploadError.sourceNotReady(until:)` for the first `times` resolves, then behave like
        /// `.standard`. Models a new photo the camera still processes.
        case notReady(times: Int, until: Date)
        /// Throw `BackupTempFileError.needsFreeSpace` from the first `times` copies for upload, after the duplicate
        /// check. Models a large video whose copy does not fit on the device.
        case needsFreeSpaceOnCopy(times: Int)
        /// Throw `error` for the first `times` resolves, then behave like `.standard`. Models a PhotoKit read failure
        /// as the photo library resolver reports it.
        case failure(any Error, times: Int)
        case cancelTaskWhileResolving
    }

    private let lock = NSLock()
    private var behaviors: [String: Behavior] = [:]
    private var remainingFailures: [String: Int] = [:]
    private var _resolveCounts: [String: Int] = [:]
    /// Fixed mtime so resolved revisions match the seeded queue rows (no drift) unless a test
    /// overrides it per source.
    let defaultModified: Date
    private var modifiedOverrides: [String: Date] = [:]
    /// Secondary filenames per source id - resolved entries become Live-Photo-style compounds.
    private var secondaryNames: [String: [String]] = [:]
    private var secondaryFileSizes: [String: Int64] = [:]
    private var metadataByIdentifier: [String: [PhotoUploadAdditionalMetadata]] = [:]
    private var deferredIdentifiers: Set<String> = []
    private var preparationProgressIdentifiers: Set<String> = []
    private var capturedPreparationHandlers: [String: BackupResourcePreparationHandler] = [:]
    private var mismatchOnceIdentifiers: Set<String> = []
    /// Secondaries, as "identifier#name", that export late; the ones in the second set export changed bytes once.
    private var deferredSecondaries: Set<String> = []
    private var mismatchOnceSecondaries: Set<String> = []
    private var materializeCounts: [String: Int] = [:]
    private var slowIdentifiers: Set<String> = []
    /// Copies for upload that fail, by key: the identifier for the main file, "identifier#name" for a secondary.
    private var copyFailures: [String: (error: any Error, left: Int)] = [:]

    /// The next `times` copies for upload of `key` throw `error`, as the photo library resolver's export does.
    func setCopyFailure(_ error: any Error, times: Int, for key: String) {
        lock.withLock { copyFailures[key] = (error, times) }
    }

    private func consumeCopyFailure(_ key: String) -> (any Error)? {
        lock.withLock {
            guard let failure = copyFailures[key], failure.left > 0 else { return nil }
            copyFailures[key] = (failure.error, failure.left - 1)
            return failure.error
        }
    }
    private var activeResolves: [String: Int] = [:]
    private var peakResolves: [String: Int] = [:]

    /// Holds each resolve of `identifier` briefly, so overlapping resolves of one source would show.
    func setSlowResolve(for identifier: String) {
        _ = lock.withLock { slowIdentifiers.insert(identifier) }
    }

    func peakConcurrentResolves(for identifier: String) -> Int {
        lock.withLock { peakResolves[identifier] ?? 0 }
    }

    private var editRevisions: [String: UploadBackupEditRevision] = [:]

    /// The edit revision that resolves report for `identifier`; `.unavailable` (edit evidence) by default.
    func setEditRevision(_ revision: UploadBackupEditRevision, for identifier: String) {
        lock.withLock { editRevisions[identifier] = revision }
    }

    func setSecondaries(_ names: [String], for identifier: String) {
        lock.withLock { secondaryNames[identifier] = names }
    }

    func setSecondaryFileSize(_ bytes: Int64, forName name: String) {
        lock.withLock { secondaryFileSizes[name] = bytes }
    }

    /// Secondary resources other than the Live Photo video, by filename, for example the original of an edit.
    private var secondaryResources: [String: UploadSourceIdentity.Resource] = [:]

    func setSecondaryResource(_ resource: UploadSourceIdentity.Resource, forName name: String) {
        lock.withLock { secondaryResources[name] = resource }
    }

    /// Member filenames per source id - the resolved entry becomes the main photo of a series compound.
    private var burstMemberNames: [String: [String]] = [:]

    func setBurstMembers(_ names: [String], for identifier: String) {
        lock.withLock { burstMemberNames[identifier] = names }
    }

    func setAdditionalMetadata(_ metadata: [PhotoUploadAdditionalMetadata], for identifier: String) {
        lock.withLock { metadataByIdentifier[identifier] = metadata }
    }

    func setDeferredMaterialization(for identifier: String, mismatchOnce: Bool = false) {
        lock.withLock {
            deferredIdentifiers.insert(identifier)
            if mismatchOnce { mismatchOnceIdentifiers.insert(identifier) }
        }
    }

    /// Makes the secondary `name` of `identifier` export late, with changed bytes on its first export if asked.
    func setDeferredSecondary(_ name: String, of identifier: String, mismatchOnce: Bool = false) {
        lock.withLock {
            deferredSecondaries.insert("\(identifier)#\(name)")
            if mismatchOnce { mismatchOnceSecondaries.insert("\(identifier)#\(name)") }
        }
    }

    func setPreparationProgress(for identifier: String) {
        _ = lock.withLock { preparationProgressIdentifiers.insert(identifier) }
    }

    func emitCapturedPreparationProgress(
        for identifier: String,
        _ progress: BackupResourcePreparationProgress
    ) {
        lock.withLock { capturedPreparationHandlers[identifier] }?(progress)
    }

    func materializeCount(for identifier: String) -> Int {
        lock.withLock { materializeCounts[identifier] ?? 0 }
    }

    init(defaultModified: Date) {
        self.defaultModified = defaultModified
    }

    func set(_ behavior: Behavior, for identifier: String) {
        lock.withLock {
            behaviors[identifier] = behavior
            if case .transientFailure(let times) = behavior { remainingFailures[identifier] = times }
            if case .diskPressure(let times) = behavior { remainingFailures[identifier] = times }
            if case .notReady(let times, _) = behavior { remainingFailures[identifier] = times }
            if case .needsFreeSpaceOnCopy(let times) = behavior { remainingFailures[identifier] = times }
            if case .failure(_, let times) = behavior { remainingFailures[identifier] = times }
        }
    }

    func setModified(_ date: Date, for identifier: String) {
        lock.withLock { modifiedOverrides[identifier] = date }
    }

    func resolveCount(for identifier: String) -> Int {
        lock.withLock { _resolveCounts[identifier] ?? 0 }
    }

    /// The Live Photo video of `identifier` that Photos reports missing, like the photo library resolver: a resolve
    /// throws `sourceReportedMissing` for it, and leaves it out only when the runner allows the omission.
    private var missingPairedVideos: [String: String] = [:]
    /// The edit recipe (adjustmentData) of `identifier` that Photos reports missing, like the photo library resolver.
    /// The value says whether the read on the device already reports it missing.
    private var missingAdjustmentRecipes: [String: (name: String, onDevice: Bool)] = [:]
    private var omissionRequests: [String: [Bool]] = [:]
    private var editRecipeOmissionRequests: [String: [BackupEditRecipeOmission]] = [:]

    func setPairedVideoReportedMissing(_ name: String?, for identifier: String) {
        lock.withLock { missingPairedVideos[identifier] = name }
    }

    /// The edit recipe that Photos reports missing. `name` must be one of the scripted secondary names. `onDevice`
    /// says whether the read on the device already reports it missing, as for a recipe that Photos lists without its
    /// file; false is a recipe that only the read from iCloud reports missing.
    func setAdjustmentRecipeReportedMissing(_ name: String?, for identifier: String, onDevice: Bool = true) {
        lock.withLock { missingAdjustmentRecipes[identifier] = name.map { ($0, onDevice) } }
    }

    /// The original of an edit (`originalPhoto`) of `identifier` that Photos reports missing on the device. The
    /// production filter decides, as for the recipe, so every resolve throws `sourceReportedMissing` for it.
    private var missingOriginals: [String: String] = [:]

    func setOriginalReportedMissing(_ name: String?, for identifier: String) {
        lock.withLock { missingOriginals[identifier] = name }
    }

    /// Whether the runner allowed the video omission, per resolve of `identifier`.
    func omissionRequests(for identifier: String) -> [Bool] {
        lock.withLock { omissionRequests[identifier] ?? [] }
    }

    /// When the runner allowed the recipe omission, per resolve of `identifier`.
    func editRecipeOmissionRequests(for identifier: String) -> [BackupEditRecipeOmission] {
        lock.withLock { editRecipeOmissionRequests[identifier] ?? [] }
    }

    private var localReadFailures: Set<String> = []
    private var failedLocalReadAdmissions: [String: Int] = [:]
    /// The most networked reads a test allows per photo. One more fails the item, so a loop ends the test, never hangs.
    static let failedLocalReadAdmissionBound = 3

    /// Every resolve of `identifier` asks for a networked read after its local read failed, as the photo library
    /// resolver does for an original in iCloud.
    func setLocalReadFails(for identifier: String) {
        _ = lock.withLock { localReadFailures.insert(identifier) }
    }

    func failedLocalReadAdmissionCount(for identifier: String) -> Int {
        lock.withLock { failedLocalReadAdmissions[identifier] ?? 0 }
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission,
        omittingMissingPairedVideo: Bool,
        omittingMissingEditRecipe: BackupEditRecipeOmission = .never
    ) async throws -> BackupResolvedResource? {
        lock.withLock { omissionRequests[entry.source.identifier, default: []].append(omittingMissingPairedVideo) }
        lock.withLock {
            editRecipeOmissionRequests[entry.source.identifier, default: []].append(omittingMissingEditRecipe)
        }
        try readAdmission(.sourceRead)
        let id = entry.source.identifier
        if lock.withLock({ localReadFailures.contains(id) }) {
            let admissions = lock.withLock {
                failedLocalReadAdmissions[id, default: 0] += 1
                return failedLocalReadAdmissions[id] ?? 0
            }
            guard admissions <= Self.failedLocalReadAdmissionBound else {
                throw UploadError.backend("networked read bound exceeded for \(id)")
            }
            try readAdmission(.afterFailedLocalRead)
        }
        return try await resolveScripted(
            entry, omittingMissingPairedVideo: omittingMissingPairedVideo,
            omittingMissingEditRecipe: omittingMissingEditRecipe)
    }

    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        try await resolveScripted(entry, omittingMissingPairedVideo: false, omittingMissingEditRecipe: .never)
    }

    private func resolveScripted(
        _ entry: UploadBackupSyncQueueEntry, omittingMissingPairedVideo: Bool,
        omittingMissingEditRecipe: BackupEditRecipeOmission
    ) async throws -> BackupResolvedResource? {
        let id = entry.source.identifier
        let isSlow = lock.withLock {
            activeResolves[id, default: 0] += 1
            peakResolves[id] = max(peakResolves[id] ?? 0, activeResolves[id] ?? 0)
            return slowIdentifiers.contains(id)
        }
        defer { lock.withLock { activeResolves[id, default: 1] -= 1 } }
        if isSlow { try? await Task.sleep(for: .milliseconds(30)) }
        let behavior: Behavior = lock.withLock {
            _resolveCounts[id, default: 0] += 1
            return behaviors[id] ?? .standard
        }
        func consumeFailure() -> Bool {
            lock.withLock {
                let left = remainingFailures[id] ?? 0
                if left > 0 {
                    remainingFailures[id] = left - 1
                    return true
                }
                return false
            }
        }
        switch behavior {
        case .missing:
            return nil
        case .transientFailure:
            if consumeFailure() { throw UploadError.backend("transient resolve failure for \(id)") }
        case .diskPressure:
            if consumeFailure() { throw BackupTempFileStore.BackupTempFileError.diskBudgetExceeded }
        case .notReady(_, let until):
            if consumeFailure() { throw UploadError.sourceNotReady(id, until: until) }
        case .failure(let error, _):
            if consumeFailure() { throw error }
        case .cancelTaskWhileResolving:
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        case .standard, .needsFreeSpaceOnCopy:
            break
        }
        // The main photo reads first, so its own failure above wins over a missing companion file.
        let missingPairedVideo = lock.withLock { missingPairedVideos[id] }
        if let missingPairedVideo, !omittingMissingPairedVideo {
            throw UploadError.sourceReportedMissing(missingPairedVideo)
        }
        // The recipe and the original go through the production filter of the photo library resolver.
        let missingRecipe = lock.withLock { missingAdjustmentRecipes[id] }
        var missingAdjustmentRecipe: String?
        if let missingRecipe {
            let error = UploadError.sourceReportedMissing(missingRecipe.name)
            let recipe = PhotoBackupExportPlan.Item(
                role: .adjustmentData, uploadFilename: missingRecipe.name, mimeType: nil,
                sourceResource: .photoKit(role: "adjustmentData", ordinal: 0))
            guard
                PhotoLibraryResourceResolver.omitsSecondary(
                    recipe, failingWith: error, omittingMissingPairedVideo: omittingMissingPairedVideo,
                    omittingMissingEditRecipe: omittingMissingEditRecipe, missingOnDevice: missingRecipe.onDevice)
            else { throw error }
            missingAdjustmentRecipe = missingRecipe.name
        }
        let missingOriginal = lock.withLock { missingOriginals[id] }
        if let missingOriginal {
            let error = UploadError.sourceReportedMissing(missingOriginal)
            let original = PhotoBackupExportPlan.Item(
                role: .originalPhoto, uploadFilename: missingOriginal, mimeType: nil,
                sourceResource: .photoKit(role: "originalPhoto", ordinal: 0))
            guard
                PhotoLibraryResourceResolver.omitsSecondary(
                    original, failingWith: error, omittingMissingPairedVideo: omittingMissingPairedVideo,
                    omittingMissingEditRecipe: omittingMissingEditRecipe, missingOnDevice: true)
            else { throw error }
        }

        // Standard resolution (also reached once a transient/disk-pressure budget is exhausted).
        do {
            let modified = lock.withLock { modifiedOverrides[id] } ?? defaultModified
            let plannedSecondaries = lock.withLock { secondaryNames[id] } ?? []
            let secondaries = plannedSecondaries.filter {
                $0 != missingPairedVideo && $0 != missingAdjustmentRecipe && $0 != missingOriginal
            }
            let secondaryResources = lock.withLock { self.secondaryResources }
            let burstMembers = lock.withLock { burstMemberNames[id] } ?? []
            let additionalMetadata = lock.withLock { metadataByIdentifier[id] } ?? []
            let isDeferred = lock.withLock { deferredIdentifiers.contains(id) }
            let snapshot = UploadBackupAssetSnapshot(
                source: entry.source,
                revision: UploadBackupRevision(date: modified),
                editRevision: lock.withLock { editRevisions[id] } ?? .unavailable,
                resourceCount: 1 + plannedSecondaries.count + burstMembers.count
            )
            let descriptor = UploadResourceDescriptor(
                source: entry.source,
                fileURL: URL(fileURLWithPath: entry.source.identifier),
                filename: entry.originalFilename,
                fileSize: entry.byteCount ?? 1,
                modificationDate: modified,
                precomputedSHA1Digest: isDeferred ? Self.digest(seed: entry.source.identifier) : nil
            )
            let materialize: (@Sendable () async throws -> UploadResourceDescriptor)?
            if isDeferred {
                materialize = { @Sendable [self] in
                    let (shouldMismatch, copyFails) = lock.withLock { () -> (Bool, Bool) in
                        materializeCounts[id, default: 0] += 1
                        var copyFails = false
                        if case .needsFreeSpaceOnCopy = behaviors[id], let left = remainingFailures[id], left > 0 {
                            remainingFailures[id] = left - 1
                            copyFails = true
                        }
                        return (mismatchOnceIdentifiers.remove(id) != nil, copyFails)
                    }
                    if copyFails {
                        throw BackupTempFileStore.BackupTempFileError.needsFreeSpace(requiredBytes: 1 << 34)
                    }
                    if let error = consumeCopyFailure(id) { throw error }
                    return UploadResourceDescriptor(
                        source: entry.source,
                        fileURL: URL(fileURLWithPath: entry.source.identifier + ".materialized"),
                        filename: entry.originalFilename,
                        fileSize: entry.byteCount ?? 1,
                        modificationDate: modified,
                        precomputedSHA1Digest: shouldMismatch
                            ? Data(repeating: 0xFF, count: 20)
                            : Self.digest(seed: entry.source.identifier)
                    )
                }
            } else {
                materialize = nil
            }
            return BackupResolvedResource(
                candidate: UploadBackupAssetCandidate(
                    snapshot: snapshot,
                    originalFilename: entry.originalFilename,
                    byteCount: entry.byteCount
                ),
                descriptor: descriptor,
                mediaType: "image/jpeg",
                additionalMetadata: additionalMetadata,
                captureDate: modified,
                secondaries: secondaries.map { name in
                    let key = "\(entry.source.identifier)#\(name)"
                    let isDeferredSecondary = lock.withLock { deferredSecondaries.contains(key) }
                    let descriptor = UploadResourceDescriptor(
                        source: UploadSourceIdentity(
                            kind: entry.source.kind,
                            identifier: entry.source.identifier,
                            resource: secondaryResources[name] ?? .livePairedVideo
                        ),
                        fileURL: URL(fileURLWithPath: key),
                        filename: name,
                        fileSize: lock.withLock { secondaryFileSizes[name] } ?? 2,
                        modificationDate: modified,
                        precomputedSHA1Digest: isDeferredSecondary ? Self.digest(seed: key) : nil
                    )
                    let materialize: (@Sendable () async throws -> UploadResourceDescriptor)? =
                        isDeferredSecondary
                        ? { @Sendable [self] in
                            let mismatch = lock.withLock {
                                materializeCounts[key, default: 0] += 1
                                return mismatchOnceSecondaries.remove(key) != nil
                            }
                            if let error = consumeCopyFailure(key) { throw error }
                            return UploadResourceDescriptor(
                                source: descriptor.source, fileURL: URL(fileURLWithPath: key + ".materialized"),
                                filename: name, fileSize: 2, modificationDate: modified,
                                precomputedSHA1Digest: mismatch
                                    ? Data(repeating: 0xFF, count: 20) : Self.digest(seed: key))
                        } : nil
                    return BackupSecondaryResource(
                        descriptor: descriptor,
                        mediaType: "video/quicktime",
                        additionalMetadata: additionalMetadata,
                        materialize: materialize
                    )
                }
                    + burstMembers.enumerated().map { ordinal, name in
                        BackupSecondaryResource(
                            descriptor: UploadResourceDescriptor(
                                source: UploadSourceIdentity(
                                    kind: entry.source.kind,
                                    identifier: entry.source.identifier,
                                    resource: .burstMember(ordinal: ordinal)
                                ),
                                fileURL: URL(fileURLWithPath: "\(entry.source.identifier)#\(name)"),
                                filename: name,
                                fileSize: 3,
                                modificationDate: modified
                            ),
                            mediaType: "image/jpeg",
                            additionalMetadata: additionalMetadata
                        )
                    },
                materialize: materialize,
                omitsMissingPairedVideo: missingPairedVideo != nil,
                omitsMissingEditRecipe: missingAdjustmentRecipe != nil
            )
        }
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler
    ) async throws -> BackupResolvedResource? {
        let reportsProgress = lock.withLock {
            preparationProgressIdentifiers.contains(entry.source.identifier)
        }
        guard reportsProgress else { return try await resolve(entry) }
        lock.withLock { capturedPreparationHandlers[entry.source.identifier] = onPreparationProgress }

        onPreparationProgress(.init(phase: .identity, fraction: 0.25))
        await Task.yield()
        guard let resolved = try await resolve(entry) else { return nil }
        onPreparationProgress(.init(phase: .identity, fraction: 1))
        await Task.yield()
        guard resolved.hasDeferredMaterialization else { return resolved }

        return BackupResolvedResource(
            candidate: resolved.candidate,
            descriptor: resolved.descriptor,
            mediaType: resolved.mediaType,
            additionalMetadata: resolved.additionalMetadata,
            captureDate: resolved.captureDate,
            secondaries: resolved.secondaries,
            materializeWithProgress: { reporter in
                reporter(.init(phase: .materializing, fraction: 0.2))
                await Task.yield()
                reporter(.init(phase: .materializing, fraction: 0.6))
                await Task.yield()
                reporter(.init(phase: .materializing, fraction: 1))
                return try await resolved.materializedDescriptor()
            },
            cleanup: resolved.cleanup
        )
    }

    private static func digest(seed: String) -> Data {
        var digest = Data(repeating: 0, count: 20)
        for (index, byte) in seed.utf8.enumerated() { digest[index % 20] ^= byte }
        return digest
    }
}

/// A resolver that implements only the plain resolve, like Album Sync and folder backups.
private struct DefaultOnlyResolver: BackupResourceResolving {
    let inner: ScriptedBackupResolver

    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        try await inner.resolve(entry)
    }
}

/// Wraps a resolver and records the edit-recipe omission note of every resolved resource.
private final class OmissionNoteRecorder: BackupResourceResolving, @unchecked Sendable {
    private let inner: any BackupResourceResolving
    private let lock = NSLock()
    private var _recipeOmissionNotes: [Bool] = []

    init(inner: any BackupResourceResolving) { self.inner = inner }

    /// The `omitsMissingEditRecipe` note of each resolved resource, in resolve order.
    var recipeOmissionNotes: [Bool] { lock.withLock { _recipeOmissionNotes } }

    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        try await inner.resolve(entry)
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission,
        omittingMissingPairedVideo: Bool,
        omittingMissingEditRecipe: BackupEditRecipeOmission
    ) async throws -> BackupResolvedResource? {
        let resolved = try await inner.resolve(
            entry, onPreparationProgress: onPreparationProgress, readAdmission: readAdmission,
            omittingMissingPairedVideo: omittingMissingPairedVideo,
            omittingMissingEditRecipe: omittingMissingEditRecipe)
        lock.withLock { _recipeOmissionNotes.append(resolved?.omitsMissingEditRecipe ?? false) }
        return resolved
    }
}

/// Wraps a resolver and reports a file claim filter, as the resolver of the macOS folder backup does.
private final class ClaimFilterReads: @unchecked Sendable {
    private let lock = NSLock()
    private var hasRead = false

    func isAfterLookahead() -> Bool {
        lock.withLock {
            defer { hasRead = true }
            return hasRead
        }
    }
}

private final class FileFilteringResolver: BackupResourceResolving, @unchecked Sendable {
    private let inner: any BackupResourceResolving
    private let filter: @Sendable () -> BackupFileClaimFilter?

    init(inner: any BackupResourceResolving, filter: BackupFileClaimFilter) {
        self.inner = inner
        self.filter = { filter }
    }

    init(inner: any BackupResourceResolving, filter: @escaping @Sendable () -> BackupFileClaimFilter?) {
        self.inner = inner
        self.filter = filter
    }

    func fileClaimFilter() -> BackupFileClaimFilter? { filter() }

    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        try await inner.resolve(entry)
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission,
        omittingMissingPairedVideo: Bool,
        omittingMissingEditRecipe: BackupEditRecipeOmission
    ) async throws -> BackupResolvedResource? {
        try await inner.resolve(
            entry, onPreparationProgress: onPreparationProgress, readAdmission: readAdmission,
            omittingMissingPairedVideo: omittingMissingPairedVideo,
            omittingMissingEditRecipe: omittingMissingEditRecipe)
    }
}

/// Removes its source while the runner still waits for the resolve, like a deletion during an iCloud download.
final class SourceRemovedDuringResolveResolver: BackupResourceResolving, @unchecked Sendable {
    private let inner: ScriptedBackupResolver
    private let lock = NSLock()
    private var cleanups = 0
    private var _onResolve: (@Sendable (UploadBackupSyncQueueEntry) async -> Void)?

    init(inner: ScriptedBackupResolver) { self.inner = inner }

    var onResolve: (@Sendable (UploadBackupSyncQueueEntry) async -> Void)? {
        get { lock.withLock { _onResolve } }
        set { lock.withLock { _onResolve = newValue } }
    }

    var cleanupCount: Int { lock.withLock { cleanups } }

    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        await onResolve?(entry)
        guard let resolved = try await inner.resolve(entry) else { return nil }
        return BackupResolvedResource(
            candidate: resolved.candidate,
            descriptor: resolved.descriptor,
            mediaType: resolved.mediaType,
            additionalMetadata: resolved.additionalMetadata,
            captureDate: resolved.captureDate,
            secondaries: resolved.secondaries,
            cleanup: { [weak self] in self?.recordCleanup() }
        )
    }

    private func recordCleanup() {
        lock.withLock { cleanups += 1 }
    }
}

/// Shared ordered event log for cross-component ordering assertions.
final class BackupEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []

    func append(_ event: String) { lock.withLock { _events.append(event) } }
    var events: [String] { lock.withLock { _events } }

    func firstIndex(of event: String) -> Int? { events.firstIndex(of: event) }
}

private final class UploadProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UploadProgress] = []
    func append(_ value: UploadProgress) { lock.withLock { values.append(value) } }
    var snapshots: [UploadProgress] { lock.withLock { values } }
}

final class BackupProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [BackupSyncProgress] = []

    func append(_ value: BackupSyncProgress) { lock.withLock { values.append(value) } }
    var snapshots: [BackupSyncProgress] { lock.withLock { values } }
}

/// Queue store spy: delegates to the real SQLite store while logging every state write.
final class SpyQueueStore: UploadBackupSyncQueueStore, @unchecked Sendable {
    private let inner: UploadBackupSyncQueueManifestStore
    private let log: BackupEventLog
    private let failsRunnableDateRead: Bool
    private let lock = NSLock()
    private var readFailed = false
    private var unknownEntryReads: Int
    /// How many `containsAny` reads answer unknown before the spy forwards to the store again. The spy stays
    /// operational and records no store failure, so a test can tell an unknown read from a broken store.
    private var unknownContainsAnyReads: Int
    var refusesMissingRemoval = false
    /// True: the removal of the settled earlier revisions of a replaced photo fails, as a failed write does.
    var refusesSettledRevisionRemoval = false
    /// The bounded row reads of these states answer unknown, as a failed statement does.
    var unknownRowReadStates: Set<UploadBackupSyncQueueState> = []
    /// True: the rows of a source answer unknown, as a failed statement does.
    var unknownSourceRows = false
    /// When set, the first keyed read after a refused receipt write answers unknown: the read that tells a removed row
    /// from a failed write.
    var unknownReadAfterRefusedMark = false
    /// True: hint writes to the claim list report success, although the spy's claims still answer `unknown` (#274).
    var acceptsLocalReadFailureHints = false
    private var unknownEntryReadCount = 0
    private var unknownContainsAnyReadCount = 0
    /// An error other than a failed read, which the keyed read throws once it is set.
    var entryReadFailure: (any Error)? {
        get { lock.withLock { foreignEntryReadFailure } }
        set { lock.withLock { foreignEntryReadFailure = newValue } }
    }
    private var foreignEntryReadFailure: (any Error)?
    var failedEntryReads: Int { lock.withLock { unknownEntryReadCount } }
    var failedContainsAnyReads: Int { lock.withLock { unknownContainsAnyReadCount } }
    private var reconciliationHook: (@Sendable (UploadRemoteCommitReconciliation) -> Bool)?
    private var stateWriteHook: (@Sendable (UploadSourceIdentity, UploadBackupSyncQueueState) -> Bool)?

    /// Runs before each receipt reaches the row, after the upload returned its uid. False fails the write as a broken
    /// store does.
    var beforeReconciliationMark: (@Sendable (UploadRemoteCommitReconciliation) -> Bool)? {
        get { lock.withLock { reconciliationHook } }
        set { lock.withLock { reconciliationHook = newValue } }
    }

    /// Runs before each state write reaches the row. False refuses the write without recording a store failure.
    var beforeStateWrite: (@Sendable (UploadSourceIdentity, UploadBackupSyncQueueState) -> Bool)? {
        get { lock.withLock { stateWriteHook } }
        set { lock.withLock { stateWriteHook = newValue } }
    }

    /// With `failsRunnableDateRead`, the read of the next due date fails as a broken SQLite read does: it returns nil
    /// and leaves the store not operational.
    init(
        inner: UploadBackupSyncQueueManifestStore, log: BackupEventLog, failsRunnableDateRead: Bool = false,
        unknownEntryReads: Int = 0, unknownContainsAnyReads: Int = 0
    ) {
        self.inner = inner
        self.log = log
        self.failsRunnableDateRead = failsRunnableDateRead
        self.unknownEntryReads = unknownEntryReads
        self.unknownContainsAnyReads = unknownContainsAnyReads
    }

    func isOperational() -> Bool { lock.withLock { !readFailed } }
    func recordedFailureCount() -> UInt64 { inner.recordedFailureCount() }

    func synchronizeToDisk() -> Bool { inner.synchronizeToDisk() }

    @discardableResult
    func upsert(_ entry: UploadBackupSyncQueueEntry) -> Bool {
        log.append("queue.upsert:\(entry.state.rawValue)")
        return inner.upsert(entry)
    }

    func decisionEntry(
        for source: UploadSourceIdentity, revision: UploadBackupRevision
    ) throws -> StoreLookup<UploadBackupSyncQueueEntry> {
        if let foreign = entryReadFailure { throw foreign }
        let unknown = lock.withLock {
            guard unknownEntryReads > 0 else { return false }
            unknownEntryReads -= 1
            unknownEntryReadCount += 1
            return true
        }
        if unknown { return .unknown }
        return try inner.decisionEntry(for: source, revision: revision)
    }

    func containsAny(in states: [UploadBackupSyncQueueState]) throws -> Bool {
        let unknown = lock.withLock {
            guard unknownContainsAnyReads > 0 else { return false }
            unknownContainsAnyReads -= 1
            unknownContainsAnyReadCount += 1
            return true
        }
        if unknown { throw SQLiteStoreUnknownReadError() }
        return try inner.containsAny(in: states)
    }

    /// A read of the spy proves its result by the health of the spy after the read, as the store does.
    private func healthy<Value>(_ read: () throws -> Value) throws -> Value {
        let value = try read()
        guard isOperational() else { throw SQLiteStoreUnknownReadError() }
        return value
    }

    func decisionEarliestRunnableEntry(
        admittingFiles files: BackupFileClaimFilter?
    ) throws -> UploadBackupSyncQueueEntry? {
        try healthy { try inner.decisionEarliestRunnableEntry(admittingFiles: files) }
    }

    func decisionEarliestEntry(in state: UploadBackupSyncQueueState) throws -> UploadBackupSyncQueueEntry? {
        try healthy { try inner.decisionEarliestEntry(in: state) }
    }

    func deferGraceVideo(_ source: UploadSourceIdentity, pass: UUID) -> Bool {
        inner.deferGraceVideo(source, pass: pass)
    }

    func decisionNextRunnableDate(
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?,
        deferringGraceVideos pass: UUID?
    ) throws -> Date? {
        if failsRunnableDateRead {
            lock.withLock { readFailed = true }
            throw SQLiteStoreUnknownReadError()
        }
        return try healthy {
            try inner.decisionNextRunnableDate(
                excludingSourcesOf: excludedSources, admittingFiles: files, deferringGraceVideos: pass)
        }
    }

    func claimRunnable(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?, deferringGraceVideos pass: UUID?
    ) -> [UploadBackupSyncQueueEntry]? {
        log.append("queue.claimRunnable")
        return inner.claimRunnable(
            limit: limit, claimedAt: claimedAt, excludingSourcesOf: excludedSources, admittingFiles: files,
            deferringGraceVideos: pass)
    }

    func addLocalReadFailureHints(_ sources: [UploadSourceIdentity]) -> Bool { acceptsLocalReadFailureHints }

    func decisionEntries(
        in state: UploadBackupSyncQueueState, updatedBefore: Date, limit: Int,
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?,
        deferringGraceVideos pass: UUID?
    ) throws -> [UploadBackupSyncQueueEntry] {
        if unknownRowReadStates.contains(state) { throw SQLiteStoreUnknownReadError() }
        return try healthy {
            try inner.decisionEntries(
                in: state, updatedBefore: updatedBefore, limit: limit, excludingSourcesOf: excludedSources,
                admittingFiles: files, deferringGraceVideos: pass)
        }
    }

    @discardableResult
    func requeueStaleActive(before cutoff: Date, updatedAt: Date) -> Int? {
        log.append("queue.requeueStaleActive")
        return inner.requeueStaleActive(before: cutoff, updatedAt: updatedAt)
    }

    @discardableResult
    func updateState(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        state: UploadBackupSyncQueueState,
        attempts: Int?,
        lastError: String?,
        updatedAt: Date
    ) -> Bool {
        log.append("queue.state:\(state.rawValue)")
        guard beforeStateWrite?(source, state) ?? true else { return false }
        return inner.updateState(
            source: source, revision: revision, state: state,
            attempts: attempts, lastError: lastError, updatedAt: updatedAt)
    }

    func restoreClaimed(_ entry: UploadBackupSyncQueueEntry, whileIn state: UploadBackupSyncQueueState) -> Bool? {
        inner.restoreClaimed(entry, whileIn: state)
    }

    func updateDismissedSourceRecheck(
        _ entry: UploadBackupSyncQueueEntry, matchingState: UploadBackupSyncQueueState, matchingLastError: String?
    ) -> Bool? {
        return inner.updateDismissedSourceRecheck(
            entry, matchingState: matchingState, matchingLastError: matchingLastError)
    }

    func remove(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        inner.remove(source: source, revision: revision)
    }
    func removeMissingSource(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        !refusesMissingRemoval && remove(source: source, revision: revision)
    }

    func removeSettledRevisions(of source: UploadSourceIdentity, except revision: UploadBackupRevision) -> Bool {
        !refusesSettledRevisionRemoval && inner.removeSettledRevisions(of: source, except: revision)
    }

    func removeSources(kind: UploadSourceIdentity.Kind, identifiers: [String]) -> Int {
        inner.removeSources(kind: kind, identifiers: identifiers)
    }

    func markNeedsRemoteReconciliation(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        reconciliation: UploadRemoteCommitReconciliation,
        lastError: String?,
        updatedAt: Date
    ) -> Bool {
        guard beforeReconciliationMark?(reconciliation) ?? true else {
            if unknownReadAfterRefusedMark { lock.withLock { unknownEntryReads += 1 } }
            return false
        }
        return inner.markNeedsRemoteReconciliation(
            source: source, revision: revision, reconciliation: reconciliation,
            lastError: lastError, updatedAt: updatedAt)
    }

    func summary() -> UploadBackupSyncQueueSummary? { inner.summary() }
    func photoGroupCounts() -> BackupPhotoGroupCounts? { inner.photoGroupCounts() }
    func count() -> Int? { inner.count() }
}

extension SpyQueueStore: UploadBackupSyncQueueObserving {
    func setChangeObserver(_ observer: (@Sendable (UploadBackupSyncQueueChange) -> Void)?) {
        inner.setChangeObserver(observer)
    }
    func changes() -> AsyncStream<UploadBackupSyncQueueChange> { inner.changes() }
    func decisionUnsettledRows() throws -> [UploadBackupQueueRowState] { try inner.decisionUnsettledRows() }
    func decisionForEachProblemEntry(_ body: (UploadBackupSyncQueueEntry) -> Bool) throws {
        try inner.decisionForEachProblemEntry(body)
    }
    func backedUpRevisions(kind: UploadSourceIdentity.Kind) -> [String: UploadBackupRevision] {
        inner.backedUpRevisions(kind: kind)
    }
    func decisionRows(
        kind: UploadSourceIdentity.Kind, identifiers: Set<String>
    ) throws -> [UploadBackupQueueRowState] {
        if unknownSourceRows { throw SQLiteStoreUnknownReadError() }
        return try inner.decisionRows(kind: kind, identifiers: identifiers)
    }
}

/// Simulates a scan upsert racing the runner immediately after it persisted a future retry. The
/// row becomes due again before `updateState` returns, exactly as a concurrent PhotoKit scan can do.
final class ReenqueueOnFirstRetryQueueStore: UploadBackupSyncQueueStore, @unchecked Sendable {
    private let inner: UploadBackupSyncQueueManifestStore
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var didReenqueue = false

    init(inner: UploadBackupSyncQueueManifestStore, now: @Sendable @escaping () -> Date) {
        self.inner = inner
        self.now = now
    }

    func isOperational() -> Bool { inner.isOperational() }
    func recordedFailureCount() -> UInt64 { inner.recordedFailureCount() }
    func synchronizeToDisk() -> Bool { inner.synchronizeToDisk() }
    func upsert(_ entry: UploadBackupSyncQueueEntry) -> Bool { inner.upsert(entry) }
    func decisionForEachProblemEntry(_ body: (UploadBackupSyncQueueEntry) -> Bool) throws {
        try inner.decisionForEachProblemEntry(body)
    }
    func decisionEntry(
        for source: UploadSourceIdentity, revision: UploadBackupRevision
    ) throws -> StoreLookup<UploadBackupSyncQueueEntry> {
        try inner.decisionEntry(for: source, revision: revision)
    }
    func containsAny(in states: [UploadBackupSyncQueueState]) throws -> Bool {
        try inner.containsAny(in: states)
    }

    func decisionEarliestRunnableEntry(
        admittingFiles files: BackupFileClaimFilter?
    ) throws -> UploadBackupSyncQueueEntry? {
        try inner.decisionEarliestRunnableEntry(admittingFiles: files)
    }
    func decisionEarliestEntry(in state: UploadBackupSyncQueueState) throws -> UploadBackupSyncQueueEntry? {
        try inner.decisionEarliestEntry(in: state)
    }
    func deferGraceVideo(_ source: UploadSourceIdentity, pass: UUID) -> Bool {
        inner.deferGraceVideo(source, pass: pass)
    }

    func decisionNextRunnableDate(
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?,
        deferringGraceVideos pass: UUID?
    ) throws -> Date? {
        try inner.decisionNextRunnableDate(
            excludingSourcesOf: excludedSources, admittingFiles: files, deferringGraceVideos: pass)
    }
    func claimRunnable(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?, deferringGraceVideos pass: UUID?
    ) -> [UploadBackupSyncQueueEntry]? {
        inner.claimRunnable(
            limit: limit, claimedAt: claimedAt, excludingSourcesOf: excludedSources, admittingFiles: files,
            deferringGraceVideos: pass)
    }
    func decisionEntries(
        in state: UploadBackupSyncQueueState, updatedBefore: Date, limit: Int,
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?,
        deferringGraceVideos pass: UUID?
    ) throws -> [UploadBackupSyncQueueEntry] {
        try inner.decisionEntries(
            in: state, updatedBefore: updatedBefore, limit: limit, excludingSourcesOf: excludedSources,
            admittingFiles: files, deferringGraceVideos: pass)
    }
    func requeueStaleActive(before cutoff: Date, updatedAt: Date) -> Int? {
        inner.requeueStaleActive(before: cutoff, updatedAt: updatedAt)
    }
    func restoreClaimed(_ entry: UploadBackupSyncQueueEntry, whileIn state: UploadBackupSyncQueueState) -> Bool? {
        inner.restoreClaimed(entry, whileIn: state)
    }
    func updateState(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        state: UploadBackupSyncQueueState,
        attempts: Int?,
        lastError: String?,
        updatedAt: Date
    ) -> Bool {
        guard
            inner.updateState(
                source: source,
                revision: revision,
                state: state,
                attempts: attempts,
                lastError: lastError,
                updatedAt: updatedAt
            )
        else { return false }
        let shouldReenqueue = lock.withLock {
            guard !didReenqueue, state == .discovered, updatedAt > now() else { return false }
            didReenqueue = true
            return true
        }
        guard shouldReenqueue,
            var entry = queueEntryForTesting(in: inner, source: source, revision: revision)
        else { return true }
        entry.state = .discovered
        entry.attempts = 0
        entry.lastError = nil
        entry.updatedAt = now()
        return inner.upsert(entry)
    }
    func remove(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        inner.remove(source: source, revision: revision)
    }
    func removeSettledRevisions(of source: UploadSourceIdentity, except revision: UploadBackupRevision) -> Bool {
        inner.removeSettledRevisions(of: source, except: revision)
    }
    func removeSources(kind: UploadSourceIdentity.Kind, identifiers: [String]) -> Int {
        inner.removeSources(kind: kind, identifiers: identifiers)
    }
    func summary() -> UploadBackupSyncQueueSummary? { inner.summary() }
    func photoGroupCounts() -> BackupPhotoGroupCounts? { inner.photoGroupCounts() }
    func count() -> Int? { inner.count() }
}

final class BackupThrottleSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [BackupThrottleInputs]

    init(_ values: [BackupThrottleInputs]) { self.values = values }

    func next() -> BackupThrottleInputs {
        lock.withLock {
            guard values.count > 1 else { return values.first ?? .unconstrained }
            return values.removeFirst()
        }
    }
}

/// Identity-resolver spy: delegates to the real pipeline while logging `recordUploaded`.
final class SpyIdentityResolver: UploadIdentityResolving, @unchecked Sendable {
    private let inner: UploadDedupePipeline
    private let log: BackupEventLog

    init(inner: UploadDedupePipeline, log: BackupEventLog) {
        self.inner = inner
        self.log = log
    }

    func confirmsCurrentBackup(mainLinkID: String, relatedLinkIDs: Set<String>) async throws -> Bool {
        try await inner.confirmsCurrentBackup(mainLinkID: mainLinkID, relatedLinkIDs: relatedLinkIDs)
    }

    func resolve(_ descriptor: UploadResourceDescriptor) async throws -> UploadPreflightResult {
        try await inner.resolve(descriptor)
    }

    func prepareRemoteIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws {
        try await inner.prepareRemoteIndex(progress: progress)
    }

    func prime(_ descriptors: [UploadResourceDescriptor]) async {
        await inner.prime(descriptors)
    }

    func recordUploaded(
        _ descriptor: UploadResourceDescriptor,
        identity: UploadIdentity,
        remoteVolumeID: String,
        remoteLinkID: String
    ) async throws {
        log.append("manifest.recordUploaded")
        try await inner.recordUploaded(
            descriptor, identity: identity,
            remoteVolumeID: remoteVolumeID, remoteLinkID: remoteLinkID)
    }

    func invalidateCachedRemoteState() async {
        log.append("manifest.invalidateCachedRemoteState")
        await inner.invalidateCachedRemoteState()
    }

    func uploadDidFail(_ descriptor: UploadResourceDescriptor) async {
        log.append("manifest.uploadDidFail")
        await inner.uploadDidFail(descriptor)
    }

    func remoteIndexPreparationNotNeeded() async {
        log.append("manifest.remoteIndexPreparationNotNeeded")
        await inner.remoteIndexPreparationNotNeeded()
    }

    func identityRecord(for source: UploadSourceIdentity) async -> UploadIdentityRecord? {
        await inner.identityRecord(for: source)
    }
}

private final class TransportCancellingStageResolver: UploadIdentityResolving, @unchecked Sendable {
    let inner: UploadDedupePipeline
    let stage: String
    let failure: any Error
    let cancelledName: String
    private let lock = NSLock()
    private var names: [String] = []
    var resolvedNames: [String] { lock.withLock { names } }
    init(inner: UploadDedupePipeline, stage: String, failure: any Error, cancelledName: String) {
        self.inner = inner
        self.stage = stage
        self.failure = failure
        self.cancelledName = cancelledName
    }
    func resolve(_ descriptor: UploadResourceDescriptor) async throws -> UploadPreflightResult {
        lock.withLock { names.append(descriptor.filename) }
        if stage == "primary", descriptor.filename == cancelledName { throw failure }
        if stage == "secondary", descriptor.filename == "cancel.mov" { throw failure }
        let result = try await inner.resolve(descriptor)
        if stage == "revalidation", descriptor.filename == "cancel.mov" {
            await inner.uploadDidFail(descriptor)
            return .init(identity: result.identity, decision: .skip(.draftExists, remoteLinkID: "foreign-draft"))
        }
        return result
    }
    func revalidateKnownRemote(_ descriptor: UploadResourceDescriptor) async throws -> UploadDuplicateDecision? {
        throw failure
    }
    func recordUploaded(
        _ descriptor: UploadResourceDescriptor, identity: UploadIdentity,
        remoteVolumeID: String, remoteLinkID: String
    ) async throws {
        try await inner.recordUploaded(
            descriptor, identity: identity, remoteVolumeID: remoteVolumeID, remoteLinkID: remoteLinkID)
    }
    func uploadDidFail(_ descriptor: UploadResourceDescriptor) async { await inner.uploadDidFail(descriptor) }
    func invalidateCachedRemoteState() async { await inner.invalidateCachedRemoteState() }
    func remoteIndexPreparationNotNeeded() async { await inner.remoteIndexPreparationNotNeeded() }
}

final class PreparationFailingIdentityResolver: UploadIdentityResolving, @unchecked Sendable {
    private let inner: any UploadIdentityResolving
    private let error: any Error
    init(inner: any UploadIdentityResolving, error: any Error = UploadError.backend("index unavailable")) {
        self.inner = inner
        self.error = error
    }

    func prepareRemoteIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws {
        await progress(.init(phase: .indexing, completed: 10, total: 100))
        throw error
    }
    func remoteIndexPreparationNotNeeded() async { await inner.remoteIndexPreparationNotNeeded() }
    func resolve(_ descriptor: UploadResourceDescriptor) async throws -> UploadPreflightResult {
        try await inner.resolve(descriptor)
    }
    func recordUploaded(
        _ descriptor: UploadResourceDescriptor,
        identity: UploadIdentity,
        remoteVolumeID: String,
        remoteLinkID: String
    ) async throws {
        try await inner.recordUploaded(
            descriptor, identity: identity, remoteVolumeID: remoteVolumeID, remoteLinkID: remoteLinkID
        )
    }
}

final class RecordFailingIdentityResolver: UploadIdentityResolving, @unchecked Sendable {
    private let inner: UploadDedupePipeline
    private let lock = NSLock()
    private var remainingFailures: Int
    private var _recordCalls = 0
    private let failure: any Error
    private let failureFilename: String?
    private let onRecordFailure: (@Sendable () -> Void)?

    var recordCalls: Int { lock.withLock { _recordCalls } }

    init(
        inner: UploadDedupePipeline, failures: Int,
        failure: any Error = UploadError.backend("simulated manifest failure"), failureFilename: String? = nil,
        onRecordFailure: (@Sendable () -> Void)? = nil
    ) {
        self.inner = inner
        remainingFailures = failures
        self.failure = failure
        self.failureFilename = failureFilename
        self.onRecordFailure = onRecordFailure
    }

    func remoteIndexPreparationNotNeeded() async { await inner.remoteIndexPreparationNotNeeded() }

    func confirmsCurrentBackup(mainLinkID: String, relatedLinkIDs: Set<String>) async throws -> Bool {
        try await inner.confirmsCurrentBackup(mainLinkID: mainLinkID, relatedLinkIDs: relatedLinkIDs)
    }

    func resolve(_ descriptor: UploadResourceDescriptor) async throws -> UploadPreflightResult {
        try await inner.resolve(descriptor)
    }

    func prepareRemoteIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws {
        try await inner.prepareRemoteIndex(progress: progress)
    }

    func prime(_ descriptors: [UploadResourceDescriptor]) async {
        await inner.prime(descriptors)
    }

    func recordUploaded(
        _ descriptor: UploadResourceDescriptor,
        identity: UploadIdentity,
        remoteVolumeID: String,
        remoteLinkID: String
    ) async throws {
        let shouldFail = lock.withLock {
            _recordCalls += 1
            guard remainingFailures > 0, failureFilename == nil || descriptor.filename == failureFilename else {
                return false
            }
            remainingFailures -= 1
            return true
        }
        if shouldFail {
            await inner.remoteCommitNeedsReconciliation(descriptor)
            onRecordFailure?()
            throw failure
        }
        try await inner.recordUploaded(
            descriptor,
            identity: identity,
            remoteVolumeID: remoteVolumeID,
            remoteLinkID: remoteLinkID
        )
    }

    func remoteCommitNeedsReconciliation(_ descriptor: UploadResourceDescriptor) async {
        await inner.remoteCommitNeedsReconciliation(descriptor)
    }

    func uploadDidFail(_ descriptor: UploadResourceDescriptor) async {
        await inner.uploadDidFail(descriptor)
    }

    func identityRecord(for source: UploadSourceIdentity) async -> UploadIdentityRecord? {
        await inner.identityRecord(for: source)
    }
}

actor StopAfterResolveIdentityResolver: UploadIdentityResolving {
    private var continuation: CheckedContinuation<Void, Never>?
    private var started = false
    private var failureSettlements = 0

    func resolve(_ descriptor: UploadResourceDescriptor) async throws -> UploadPreflightResult {
        started = true
        await withCheckedContinuation { continuation = $0 }
        let digest = Data(repeating: 0x11, count: 20)
        return UploadPreflightResult(
            identity: UploadIdentity(
                correctedName: descriptor.filename,
                nameHash: "name-hash",
                sha1Hex: UploadContentSHA1.hexString(digest: digest),
                sha1Digest: digest,
                contentHash: "content-hash"
            ),
            decision: .upload
        )
    }

    func recordUploaded(
        _ descriptor: UploadResourceDescriptor,
        identity: UploadIdentity,
        remoteVolumeID: String,
        remoteLinkID: String
    ) async throws {}

    func uploadDidFail(_ descriptor: UploadResourceDescriptor) async {
        failureSettlements += 1
    }

    func hasStarted() -> Bool { started }
    func resumeResolve() {
        continuation?.resume()
        continuation = nil
    }
    func settlementCount() -> Int { failureSettlements }
}

/// Uploader that "crashes" after the remote side already accepted the bytes: the first call
/// registers an active remote duplicate with the checker, then throws - simulating a process
/// death between upload success and the manifest write.
final class CrashAfterUploadUploader: PhotoUploading, @unchecked Sendable {
    let capabilities = UploadBackendCapabilities.sdkUploader
    private let lock = NSLock()
    private let checker: FakeChecker
    private let contentHashByName: [String: String]
    private var _attempts = 0

    init(checker: FakeChecker, contentHashByName: [String: String]) {
        self.checker = checker
        self.contentHashByName = contentHashByName
    }

    var attempts: Int { lock.withLock { _attempts } }

    func upload(
        _ request: PhotoUploadRequest, onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        let attempt: Int = lock.withLock {
            _attempts += 1
            return _attempts
        }
        let nameHash = "nh(\(request.name))"
        checker.remoteItemsByNameHash[nameHash] = [
            RemotePhotoDuplicate(
                nameHash: nameHash,
                contentHash: contentHashByName[request.name],
                linkState: .active,
                linkID: "remote-\(request.name)"
            )
        ]
        if attempt == 1 {
            throw UploadError.backend("process died after server accepted the upload")
        }
        return testUID(request.name)
    }

    func cancel(token: UUID) async {}
}

/// First transfer never completes until cancelled; the retry succeeds. Models an SDK continuation
/// that otherwise leaves one queue row in `.uploading` forever.
final class StallOnceUploader: PhotoUploading, @unchecked Sendable {
    let capabilities = UploadBackendCapabilities.sdkUploader
    private let lock = NSLock()
    private var attempts = 0
    private var cancellationCount = 0
    private var stalledContinuation: CheckedContinuation<PhotoUID, Error>?

    var uploadAttempts: Int { lock.withLock { attempts } }
    var cancellations: Int { lock.withLock { cancellationCount } }

    func upload(
        _ request: PhotoUploadRequest,
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        let attempt = lock.withLock {
            attempts += 1
            return attempts
        }
        onProgress(UploadProgress(phase: .uploading, fraction: 0))
        if attempt > 1 { return testUID(request.name) }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { stalledContinuation = continuation }
        }
    }

    func cancel(token: UUID) async {
        let continuation: CheckedContinuation<PhotoUID, Error>? = lock.withLock {
            cancellationCount += 1
            defer { stalledContinuation = nil }
            return stalledContinuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

/// The runtime network of a test, changed while the runner works.
final class BackupNetworkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var inputs: BackupThrottleInputs

    init(_ inputs: BackupThrottleInputs) { self.inputs = inputs }

    var current: BackupThrottleInputs { lock.withLock { inputs } }
    func set(_ inputs: BackupThrottleInputs) { lock.withLock { self.inputs = inputs } }
}

/// Calls `onUpload` when a transfer starts, for example to leave Wi-Fi under it. Then it fails with `failure`, or
/// uploads through `inner`.
final class NetworkChangingUploader: PhotoUploading, @unchecked Sendable {
    let capabilities = UploadBackendCapabilities.sdkUploader
    private let inner: MockUploader
    private let failure: (any Error)?
    private let onUpload: @Sendable () -> Void
    private let lock = NSLock()
    private var recorded: [PhotoUploadRequest] = []

    init(inner: MockUploader, failure: (any Error)? = nil, onUpload: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.failure = failure
        self.onUpload = onUpload
    }

    var requests: [PhotoUploadRequest] { lock.withLock { recorded } }

    func upload(
        _ request: PhotoUploadRequest,
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        lock.withLock { recorded.append(request) }
        onUpload()
        if let failure { throw failure }
        return try await inner.upload(request, onProgress: onProgress)
    }

    func cancel(token: UUID) async { await inner.cancel(token: token) }
}

/// The "Use Cellular Data" setting, changed by a test while a pass runs.
final class SettingBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Bool
    init(usesMobileData: Bool) { current = usesMobileData }
    var value: Bool { lock.withLock { current } }
    func set(_ value: Bool) { lock.withLock { current = value } }
}

final class BackupProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var progress: BackupSyncProgress?

    var value: BackupSyncProgress? { lock.withLock { progress } }
    func set(_ progress: BackupSyncProgress) { lock.withLock { self.progress = progress } }
}

/// A transfer that runs until it is cancelled, and reports when it started.
final class RunningUntilCancelledUploader: PhotoUploading, @unchecked Sendable {
    let capabilities = UploadBackendCapabilities.sdkUploader
    let started = BackupUploadTestLatch()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PhotoUID, Error>?
    private var cancellationCount = 0
    private var recorded: [PhotoUploadRequest] = []

    var cancellations: Int { lock.withLock { cancellationCount } }
    var requests: [PhotoUploadRequest] { lock.withLock { recorded } }

    func upload(
        _ request: PhotoUploadRequest,
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        onProgress(UploadProgress(phase: .uploading, fraction: 0))
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                recorded.append(request)
                self.continuation = continuation
            }
            Task { await started.signal() }
        }
    }

    func cancel(token: UUID) async {
        let continuation: CheckedContinuation<PhotoUID, Error>? = lock.withLock {
            cancellationCount += 1
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

actor BackupUploadTestLatch {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func signal() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        pending.forEach { $0.resume() }
    }

    func isSignaled() -> Bool { signaled }
}

/// Ignores Swift task cancellation until its upload and native-cancel latches are released.
/// This models an SDK continuation that can return late after the caller requests cancellation.
final class NonCooperativeBackupUploader: PhotoUploading, @unchecked Sendable {
    let capabilities = UploadBackendCapabilities.sdkUploader
    let uploadStarted = BackupUploadTestLatch()
    let uploadRelease = BackupUploadTestLatch()
    let cancelStarted = BackupUploadTestLatch()
    let cancelRelease = BackupUploadTestLatch()

    private let lock = NSLock()
    private var _uploadAttempts = 0
    private var _cancellations = 0

    var uploadAttempts: Int { lock.withLock { _uploadAttempts } }
    var cancellations: Int { lock.withLock { _cancellations } }

    func upload(
        _ request: PhotoUploadRequest,
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        lock.withLock { _uploadAttempts += 1 }
        onProgress(UploadProgress(phase: .uploading, fraction: 0))
        await uploadStarted.signal()
        await uploadRelease.wait()
        return testUID(request.name)
    }

    func cancel(token: UUID) async {
        lock.withLock { _cancellations += 1 }
        await cancelStarted.signal()
        await cancelRelease.wait()
    }
}

/// Commits the photo named `gatedName`, then holds the uid at a gate: the uid reaches the runner only after a
/// cancellation or a timeout decided the upload race. Native cancellation returns at once, as the bridge does for a
/// finished upload. Other names return at once.
final class CommitThenGateUploader: PhotoUploading, @unchecked Sendable {
    let capabilities = UploadBackendCapabilities.sdkUploader
    let committed = BackupUploadTestLatch()
    let cancelled = BackupUploadTestLatch()
    let returnGate = BackupUploadTestLatch()
    let gatedName: String

    private let lock = NSLock()
    private var _uploads: [String] = []
    private var _cancellations = 0

    var uploads: [String] { lock.withLock { _uploads } }
    var cancellations: Int { lock.withLock { _cancellations } }

    init(gatedName: String) { self.gatedName = gatedName }

    func upload(
        _ request: PhotoUploadRequest,
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        lock.withLock { _uploads.append(request.name) }
        onProgress(UploadProgress(phase: .uploading, fraction: 0))
        guard request.name == gatedName else { return testUID(request.name) }
        await committed.signal()
        await returnGate.wait()
        return testUID(request.name)
    }

    func cancel(token: UUID) async {
        lock.withLock { _cancellations += 1 }
        await cancelled.signal()
    }
}

final class BackupSyncRunnerTests: XCTestCase {
    private var tempDir: URL!
    private var clock: BackupTestClock!
    private var queueStore: UploadBackupSyncQueueManifestStore!
    private var stateStore: MemoryBackupStateStore!
    private var preflight: UploadBackupPreflightIndex!
    private var identityStore: FakeIdentityStore!
    private var hasher: FakeHasher!
    private var checker: FakeChecker!
    private var resolver: ScriptedBackupResolver!
    private var uploader: MockUploader!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-sync-runner-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        clock = BackupTestClock()
        queueStore = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: tempDir.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)
            ))
        stateStore = MemoryBackupStateStore()
        preflight = UploadBackupPreflightIndex(store: stateStore, now: { [clock] in clock!.now })
        identityStore = FakeIdentityStore()
        hasher = FakeHasher()
        checker = FakeChecker()
        resolver = ScriptedBackupResolver(defaultModified: clock.now.addingTimeInterval(-3600))
        uploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
        checker.committedVisibility = { [uploader] linkID in
            guard let upload = uploader?.uploaded.last(where: { $0.uid.nodeID == linkID }) else { return nil }
            return RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: upload.request.mainPhotoUID?.nodeID, hasExplicitState: true)
        }
    }

    override func tearDownWithError() throws {
        queueStore.close()
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testItemCancellationAtPrimarySecondaryAndRevalidationRetriesOnlyItsItem() async throws {
        let errors: [any Error] = [
            CancellationError(), URLError(.cancelled), UploadError.cancelled,
            UploadError.transport(code: -999, message: "cancelled"),
        ]
        for stage in ["materialization", "primary", "secondary", "revalidation"] {
            for (index, failure) in errors.enumerated() {
                let queue = try XCTUnwrap(
                    UploadBackupSyncQueueManifestStore(
                        url: tempDir.appendingPathComponent(UUID().uuidString + ".sqlite")))
                defer { queue.close() }
                let name = "\(stage)-\(index).heic"
                let entry = UploadBackupSyncQueueEntry(
                    source: .file(URL(fileURLWithPath: "/backup/\(name)")),
                    revision: UploadBackupRevision(date: resolver.defaultModified), originalFilename: name,
                    byteCount: 4, state: .discovered, attempts: 0, updatedAt: clock.now.addingTimeInterval(-60))
                XCTAssertTrue(queue.upsert(entry))
                let laterName = "later-\(stage)-\(index).jpg"
                let later = UploadBackupSyncQueueEntry(
                    source: .file(URL(fileURLWithPath: "/backup/\(laterName)")),
                    revision: entry.revision, originalFilename: laterName, byteCount: 4,
                    state: .discovered, attempts: 0, updatedAt: clock.now.addingTimeInterval(-30))
                XCTAssertTrue(queue.upsert(later))
                if stage == "materialization" {
                    resolver.set(.failure(failure, times: 1), for: entry.source.identifier)
                } else if stage != "primary" {
                    resolver.setSecondaries(["cancel.mov", "later.mov"], for: entry.source.identifier)
                    resolver.setSecondaryResource(.photoKit(role: "test", ordinal: 1), forName: "later.mov")
                }
                let localUploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
                let identity = TransportCancellingStageResolver(
                    inner: UploadDedupePipeline(
                        store: FakeIdentityStore(), hasher: FakeHasher(), checker: FakeChecker()),
                    stage: stage, failure: failure, cancelledName: name)
                let runner = makeRunner(
                    uploader: localUploader, identityResolver: identity, queue: queue,
                    throttle: BackupThrottlePolicy(baseConcurrency: 1))
                let finished = expectation(description: "item cancellation leaves later work runnable")
                let progressBox = BackupProgressBox()
                let drain = Task {
                    let result = await runner.runUntilDrained(mode: .eligibleOnly)
                    progressBox.set(result)
                    finished.fulfill()
                    return result
                }
                await fulfillment(of: [finished], timeout: 2)
                if progressBox.value == nil {
                    drain.cancel()
                    await runner.stop()  // Cleanup only after failed completion.
                }
                let progress = await drain.value
                let row = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
                XCTAssertEqual(row.attempts, 0, "an environmental cancellation must not spend the item budget")
                let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
                XCTAssertEqual(issue.kind, .unknown)
                XCTAssertEqual(issue.detail, UploadError.cancelled.errorDescription)
                XCTAssertEqual(issue.automaticRetryAttempt, 1)
                XCTAssertNotNil(issue.nextAttemptAt)
                XCTAssertEqual(row.state, .discovered)
                XCTAssertEqual(progress.failed, 0)
                XCTAssertTrue(identity.resolvedNames.contains(laterName), "one item cannot stop later work")
                XCTAssertTrue(localUploader.requests.map(\.name).contains(laterName))
                XCTAssertFalse(identity.resolvedNames.contains("later.mov"), "no later resource after cancellation")
                XCTAssertFalse(localUploader.requests.map(\.name).contains("later.mov"))
                XCTAssertEqual(try queue.entry(for: later.source, revision: later.revision)?.state, .completed)
                do {
                    try await runner.checkCancellation()
                } catch {
                    XCTFail("item cancellation must not cancel the operation: \(error)")
                }
            }
        }
    }

    func testEnvironmentalCancellationKeepsBudgetAndCapsBackoffAcrossDrains() async throws {
        let entry = seedEntry("interrupted.heic", attempts: 2)
        resolver.set(.failure(CancellationError(), times: 34), for: entry.source.identifier)
        let runner = makeRunner(
            retry: BackupRetryPolicy(baseDelay: 1, maxDelay: 900, maxAttempts: 4),
            throttle: BackupThrottlePolicy(baseConcurrency: 1))
        for attempt in 1...34 {
            let before = clock.now
            _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
            let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(
                resolver.resolveCount(for: entry.source.identifier), attempt, "one interrupted attempt per drain")
            XCTAssertEqual(row.state, .discovered)
            XCTAssertEqual(row.attempts, 2)
            let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
            XCTAssertEqual(issue.kind, .unknown)
            XCTAssertEqual(issue.detail, UploadError.cancelled.errorDescription)
            XCTAssertEqual(issue.automaticRetryAttempt, min(32, attempt))
            let delay = min(900, max(30, pow(2, Double(min(32, attempt) - 1))))
            XCTAssertEqual(row.updatedAt, before.addingTimeInterval(delay))
            XCTAssertEqual(issue.nextAttemptAt, row.updatedAt)
            XCTAssertTrue(uploader.requests.isEmpty)
            try await runner.checkCancellation()
            clock.advance(by: 1000)
        }
        _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.count, 1)
    }

    func testInterruptedSourceLimitEndsTheDrainAndRetainsEveryRowForTheNextDrain() async throws {
        let entries = (0..<70).map { seedEntry("interrupted-limit-\($0).heic") }
        for entry in entries {
            resolver.set(.failure(CancellationError(), times: 1), for: entry.source.identifier)
        }
        let runner = makeRunner(throttle: BackupThrottlePolicy(baseConcurrency: 1))
        let startedAt = clock.now
        _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
        XCTAssertTrue(queueStore.isOperational())
        XCTAssertEqual(
            entries.reduce(0) { $0 + resolver.resolveCount(for: $1.source.identifier) }, 64,
            "the drain must stop admitting sources at the exclusion limit")
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(clock.now, startedAt, "the bounded drain must not wait for deferred rows")
        XCTAssertEqual(queueStore.summary()!.checkingActive, 0)
        for entry in entries {
            let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(row.state, .discovered)
            XCTAssertEqual(row.attempts, 0)
            if resolver.resolveCount(for: entry.source.identifier) == 1 {
                XCTAssertEqual(row.updatedAt, startedAt.addingTimeInterval(30))
                XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.nextAttemptAt, row.updatedAt)
            } else {
                XCTAssertEqual(row.updatedAt, entry.updatedAt)
            }
            resolver.set(.standard, for: entry.source.identifier)
        }
        try await runner.checkCancellation()
        clock.advance(by: 30)
        _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
        XCTAssertTrue(queueStore.isOperational())
        for entry in entries {
            XCTAssertEqual(state(of: entry), .completed)
            XCTAssertEqual(uploader.requests.filter { $0.name == entry.originalFilename }.count, 1)
        }
        XCTAssertEqual(uploader.requests.count, entries.count)
        XCTAssertEqual(queueStore.summary()!.checkingActive, 0)
        try await runner.checkCancellation()
    }

    func testCancelledSourceCannotBeReclaimedAfterScanUpsertInTheSameDrain() async throws {
        let entry = seedEntry("scan-race.heic")
        resolver.set(.failure(CancellationError(), times: 2), for: entry.source.identifier)
        let queue = ReenqueueOnFirstRetryQueueStore(inner: queueStore, now: { [clock] in clock!.now })
        let runner = makeRunner(queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1))
        _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
        XCTAssertEqual(
            resolver.resolveCount(for: entry.source.identifier), 1,
            "a scan cannot restart interrupted work in its drain")
        XCTAssertEqual(state(of: entry), .discovered)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(queueStore.summary()!.checkingActive, 0)
    }

    func testCancellationDefersAlreadyClaimedRevisionsWithoutLeavingActiveRows() async throws {
        let first = seedEntry("claimed-revisions.heic", attempts: 2)
        let second = seedEntry("claimed-revisions.heic", revisionOffset: 1)
        resolver.set(.failure(CancellationError(), times: 2), for: first.source.identifier)
        let runner = makeRunner(throttle: BackupThrottlePolicy(baseConcurrency: 2))
        _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
        XCTAssertEqual(resolver.resolveCount(for: first.source.identifier), 1)
        XCTAssertEqual(state(of: first), .discovered)
        XCTAssertEqual(state(of: second), .discovered)
        XCTAssertEqual(try queueStore.entry(for: first.source, revision: first.revision)?.attempts, 2)
        XCTAssertEqual(try queueStore.entry(for: second.source, revision: second.revision)?.attempts, 0)
        XCTAssertEqual(queueStore.summary()!.checkingActive, 0)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testSettlementFailureDefersOnlyMetadataOncePerDrainAndKeepsItsCause() async throws {
        let entry = seedEntry("settlement-cause.heic")
        let identity = RecordFailingIdentityResolver(
            inner: makePipeline(), failures: 2, failure: UploadError.backend("manifest write rejected"))
        let runner = makeRunner(identityResolver: identity, throttle: BackupThrottlePolicy(baseConcurrency: 1))
        var receipt: UploadRemoteCommitReconciliation?
        for attempt in 1...2 {
            let before = clock.now
            _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
            let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(identity.recordCalls, attempt, "settlement must return after its first metadata failure")
            XCTAssertEqual(row.state, .needsRemoteReconciliation)
            XCTAssertEqual(row.attempts, 0)
            let current = try XCTUnwrap(row.remoteCommitReconciliation)
            if let receipt { XCTAssertEqual(current, receipt) } else { receipt = current }
            let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
            XCTAssertEqual(issue.detail, "manifest write rejected")
            XCTAssertEqual(issue.automaticRetryAttempt, attempt)
            XCTAssertEqual(row.updatedAt, before.addingTimeInterval(30))
            XCTAssertEqual(issue.nextAttemptAt, row.updatedAt)
            XCTAssertEqual(uploader.requests.count, 1)
            clock.advance(by: 1000)
        }
        _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
        XCTAssertTrue([.completed, .alreadyBackedUp].contains(try XCTUnwrap(state(of: entry))))
        XCTAssertEqual(uploader.requests.count, 1)
    }

    func testMissingPersistedReceiptDiagnosesAndRefusesFurtherWork() async throws {
        for removeRow in [false, true] {
            let entry = seedEntry("missing-receipt-\(removeRow).heic", ageSeconds: 120)
            let later = seedEntry("after-missing-receipt-\(removeRow).heic")
            let diagnostic = "backup.remoteCommitReconciliationUnavailable"
            let before = PhotoDiagnostics.shared.counter(diagnostic)
            let hashes = expectedHashes(id: entry.originalFilename)
            let identity = RecordFailingIdentityResolver(
                inner: makePipeline(), failures: 1,
                onRecordFailure: { [queueStore, clock, checker] in
                    // The upload committed before local settlement failed. The remote lookup sees that copy.
                    checker!.remoteItemsByNameHash[hashes.nameHash] = [
                        RemotePhotoDuplicate(
                            nameHash: hashes.nameHash, contentHash: hashes.contentHash,
                            linkState: .active, linkID: testUID(entry.originalFilename).nodeID)
                    ]
                    if removeRow {
                        XCTAssertTrue(queueStore!.remove(source: entry.source, revision: entry.revision))
                    } else {
                        XCTAssertTrue(
                            queueStore!.updateState(
                                source: entry.source, revision: entry.revision, state: .discovered,
                                attempts: nil, lastError: nil, updatedAt: clock!.now))
                    }
                })
            let runner = makeRunner(identityResolver: identity, throttle: BackupThrottlePolicy(baseConcurrency: 1))
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            XCTAssertEqual(PhotoDiagnostics.shared.counter(diagnostic), before + 1)
            XCTAssertEqual(identity.recordCalls, 1)
            XCTAssertEqual(uploader.requests.filter { $0.name == entry.originalFilename }.count, 1)
            XCTAssertFalse(uploader.requests.contains { $0.name == later.originalFilename })
            XCTAssertNil(try queueStore.entry(for: entry.source, revision: entry.revision)?.remoteCommitReconciliation)
            if removeRow { XCTAssertNil(try queueStore.entry(for: entry.source, revision: entry.revision)) }
            let lookupsBefore = checker.nameLookupAttemptCount
            if removeRow { XCTAssertTrue(queueStore.upsert(entry)) }
            _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
            XCTAssertGreaterThan(checker.nameLookupAttemptCount, lookupsBefore)
            XCTAssertEqual(state(of: entry), .alreadyBackedUp)
            XCTAssertEqual(state(of: later), .completed)
            XCTAssertEqual(uploader.requests.filter { $0.name == entry.originalFilename }.count, 1)
            XCTAssertEqual(uploader.requests.filter { $0.name == later.originalFilename }.count, 1)
            XCTAssertTrue(queueStore.isOperational())
            _ = queueStore.remove(source: entry.source, revision: entry.revision)
            _ = queueStore.remove(source: later.source, revision: later.revision)
        }
    }

    func testExplicitStopRetainsOperationCancellationWithoutPolicyDeferral() async throws {
        let entry = seedEntry("stop-owner.heic")
        let running = RunningUntilCancelledUploader()
        let runner = makeRunner(uploader: running)
        let drain = Task { await runner.runUntilDrained(mode: .eligibleOnly) }
        await running.started.wait()
        await runner.stop()
        _ = await drain.value
        do {
            try await runner.checkCancellation()
            XCTFail("explicit Stop must retain operation cancellation")
        } catch { XCTAssertTrue(UploadError.isCancellation(error)) }
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
        XCTAssertEqual(state(of: entry), .queuedForUpload)
    }

    func testCancelledPassRetainsOperationCancellation() async throws {
        let entry = seedEntry("cancelled-pass.heic")
        let running = RunningUntilCancelledUploader()
        let runner = makeRunner(uploader: running)
        let drain = Task { await runner.runUntilDrained(mode: .eligibleOnly) }
        await running.started.wait()
        drain.cancel()
        _ = await drain.value
        do {
            try await runner.checkCancellation()
            XCTFail("a cancelled pass must retain operation cancellation")
        } catch { XCTAssertTrue(UploadError.isCancellation(error)) }
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
        XCTAssertEqual(state(of: entry), .queuedForUpload)
        XCTAssertEqual(running.cancellations, 1)
    }

    func testItemCancelledCommittedReceiptRetainsReconciliationWithoutCancellingThePass() async throws {
        for secondary in [false, true] {
            for failure in [
                CancellationError() as any Error, URLError(.cancelled), UploadError.cancelled,
                UploadError.transport(code: -999, message: "cancelled"),
            ] {
                let queue = try XCTUnwrap(
                    UploadBackupSyncQueueManifestStore(
                        url: tempDir.appendingPathComponent(UUID().uuidString + ".sqlite")))
                defer { queue.close() }
                let name = UUID().uuidString + ".heic"
                let entry = UploadBackupSyncQueueEntry(
                    source: .file(URL(fileURLWithPath: "/backup/\(name)")),
                    revision: UploadBackupRevision(date: resolver.defaultModified), originalFilename: name,
                    byteCount: 4, state: .discovered, attempts: 0, updatedAt: clock.now.addingTimeInterval(-60))
                XCTAssertTrue(queue.upsert(entry))
                let secondaryName = UUID().uuidString + ".mov"
                if secondary { resolver.setSecondaries([secondaryName], for: entry.source.identifier) }
                let replayChecker = FakeChecker()
                replayChecker.committedVisibility = checker.committedVisibility
                let inner = UploadDedupePipeline(
                    store: FakeIdentityStore(), hasher: FakeHasher(), checker: replayChecker)
                let identity = RecordFailingIdentityResolver(
                    inner: inner, failures: 2, failure: failure,
                    failureFilename: secondary ? secondaryName : name)
                let runner = makeRunner(
                    identityResolver: identity, queue: queue,
                    throttle: BackupThrottlePolicy(baseConcurrency: 1))
                for pass in 0..<2 {
                    _ = await runner.runUntilDrained(mode: .eligibleOnly)
                    do {
                        try await runner.checkCancellation()
                    } catch { XCTFail("receipt cancellation belongs to its item on pass \(pass): \(error)") }
                    let row = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
                    XCTAssertEqual(row.state, .needsRemoteReconciliation)
                    XCTAssertNotNil(row.remoteCommitReconciliation)
                    XCTAssertEqual(row.attempts, 0)
                    let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
                    XCTAssertEqual(
                        issue.detail, (failure as? LocalizedError)?.errorDescription ?? failure.localizedDescription)
                    XCTAssertEqual(issue.automaticRetryAttempt, pass + 1)
                    XCTAssertEqual(row.updatedAt, issue.nextAttemptAt)
                    clock.advance(by: 1000)
                }
                _ = await runner.runUntilDrained(mode: .eligibleOnly)
                let settled = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
                XCTAssertTrue([.completed, .alreadyBackedUp].contains(settled.state))
                XCTAssertNil(settled.remoteCommitReconciliation)
                XCTAssertEqual(uploader.requests.filter { $0.name == name }.count, 1)
                if secondary { XCTAssertEqual(uploader.requests.filter { $0.name == secondaryName }.count, 1) }
            }
        }
    }

    func testUnavailableQueueStartsNoWorkAndCannotLookDrained() async throws {
        _ = seedEntry("must-remain-pending.heic")
        queueStore.close()

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()
        let queueIsOperational = await runner.isQueueOperational()

        XCTAssertFalse(queueIsOperational)
        XCTAssertFalse(progress.isRunning)
        XCTAssertTrue(uploader.requests.isEmpty, "a failed queue read must never start an upload")
    }

    func testDiskPressureNeverBurnsRetryBudgetAndRecovers() async throws {
        // More disk-pressure failures than the park threshold must not consume retry attempts.
        // Disk pressure must not park an item as `.failed`.
        let entry = seedEntry("crowded.jpg")
        resolver.set(.diskPressure(times: 7), for: entry.source.identifier)

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed, "disk pressure must never park an item as failed")
        XCTAssertEqual(uploader.requests.count, 1)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 8, "7 pressure failures, then success")
    }

    /// A PhotoKit read failure as the photo library resolver reports it.
    private func photoKitFailure(_ code: PHPhotosError.Code, for name: String) -> any Error {
        PhotoLibraryResourceResolver.normalizedPhotoKitError(
            NSError(domain: PHPhotosErrorDomain, code: code.rawValue), filename: name)
    }

    func testPhotosThatWaitForICloudDoNotSlowDownPhotosOnTheDevice() async throws {
        // Claimed first: the oldest rows of the same revision.
        let waiting = (0..<2).map { seedEntry("cloud-\($0).heic", ageSeconds: 600) }
        for entry in waiting {
            resolver.set(
                .failure(photoKitFailure(.networkAccessRequired, for: entry.originalFilename), times: 1),
                for: entry.source.identifier)
        }
        let first = seedEntry("first.jpg", ageSeconds: 120)
        let second = seedEntry("second.jpg")
        let transfers = HeldTransferUploader(held: ["first.jpg"])
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        let secondStarted = await pollUntil { transfers.started.contains("second.jpg") }
        transfers.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(secondStarted, "two photos on the device upload at once while two others wait for iCloud")
        XCTAssertEqual(progress.uploaded, 4)
        for entry in waiting + [first, second] {
            XCTAssertEqual(state(of: entry), .completed)
            XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
        }
    }

    func testAPhotoThatWaitsForICloudWaitsWithItsOwnReasonAndWithoutAnAttempt() async throws {
        let entry = seedEntry("cloud.heic")
        resolver.set(
            .failure(photoKitFailure(.networkAccessRequired, for: "cloud.heic"), times: 2), for: entry.source.identifier
        )

        let runner = makeRunner()
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .discovered, "a state that older builds know, never a failure")
        XCTAssertEqual(row.attempts, 0)
        let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
        XCTAssertEqual(issue.kind, .unknown, "Photos waits, not the connection")
        XCTAssertEqual(issue.detail, BackupItemOutcome.sourceUnavailableDetail)
        XCTAssertEqual(issue.automaticRetryAttempt, 1)
        XCTAssertEqual(issue.nextAttemptAt, row.updatedAt)
        let item = BackupFailedItem(entry: row, now: clock.now)
        XCTAssertEqual(item.reason, L10n.string("backup.issue_source_unavailable"))
        XCTAssertNotEqual(item.reason, L10n.string("backup.issue_network"))
        XCTAssertEqual(item.category, .automatic)

        // The wait grows like a network retry, and the photo uploads once Photos hands it out.
        _ = await runner.runUntilDrained()
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 3)
        XCTAssertEqual(clock.sleeps, [1, 2])
        XCTAssertEqual(uploader.requests.count, 1)
    }

    private func storedRecord(of entry: UploadBackupSyncQueueEntry) throws -> BackupIssueRecord {
        let row = try queueStore.entry(for: entry.source, revision: entry.revision)
        return try XCTUnwrap(BackupIssueRecord.decode(row?.lastError))
    }

    /// A Photos request that never moves holds the one heavy-work permit only until its no-progress bound: then the
    /// other photo gets the permit and uploads, and the stalled photo waits five minutes, then longer, without an
    /// attempt (#1674). The other upload still runs during the first wait, so the pass claims the stalled photo once
    /// more, and ends after the second stall.
    func testAStalledPhotosRequestFreesTheOnePermitAndWaitsFiveMinutesWithoutAnAttempt() async throws {
        let stalledEntry = seedEntry("edited.heic", ageSeconds: 600)
        let other = seedEntry("other.jpg")
        let stalling = StallingPhotoKitResolver(inner: resolver, stalled: stalledEntry.source.identifier)
        let coordinator = LibraryResourceCoordinator(runtimeState: LibraryRuntimeState())
        let transfers = HeldTransferUploader(held: ["other.jpg"])
        let scheduler = ReleaseUploadOnSecondWaitClock(clock: clock, uploader: transfers)
        let runner = makeRunner(
            uploader: transfers, resolver: stalling, retry: BackupRetryPolicy(), resourceCoordinator: coordinator,
            schedulerClock: scheduler)
        let started = ContinuousClock.now
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(30), "nobody waited for the inactivity bound")
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(state(of: other), .completed, "the other photo gets the permit and uploads")
        XCTAssertEqual(stalling.peakConcurrentResolves, 1, "one heavy-work permit: the resolves never overlap")
        XCTAssertEqual(stalling.stalledResolveCount, 2)
        XCTAssertEqual(scheduler.waits, [300, 600], "the next claim follows a wait of five minutes, then longer")
        XCTAssertEqual(stalling.cancellations.values, [77, 77], "each bound cancelled")
        let row = try XCTUnwrap(queueStore.entry(for: stalledEntry.source, revision: stalledEntry.revision))
        XCTAssertEqual(row.state, .discovered, "the photo waits; nothing uploads without its resource")
        XCTAssertEqual(row.attempts, 0, "a stalled request does not use up an attempt")
        let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
        XCTAssertEqual(issue.detail, BackupItemOutcome.sourceUnavailableDetail, "the same reason as every iCloud wait")
        XCTAssertEqual(issue.automaticRetryAttempt, 2)
        XCTAssertEqual(issue.nextAttemptAt, clock.now.addingTimeInterval(600))
    }

    /// Each further stall of the same photo doubles its wait up to the longest regular retry wait, so one stalled photo
    /// holds the permit for an ever smaller share of the time. A regular iCloud wait keeps its one-second start.
    func testRepeatedStalledPhotosRequestsWaitFiveTenThenFifteenMinutes() async throws {
        let entry = seedEntry("stalled.heic")
        resolver.set(
            .failure(UploadError.sourceUnavailable("stalled.heic", stalledRequest: true), times: 4),
            for: entry.source.identifier)
        let runner = makeRunner(retry: BackupRetryPolicy())
        var waits: [TimeInterval] = []
        for _ in 0..<4 {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            let next = try XCTUnwrap(storedRecord(of: entry).nextAttemptAt)
            let wait = next.timeIntervalSince(clock.now)
            waits.append(wait)
            clock.advance(by: wait + 1)
        }
        XCTAssertEqual(waits, [300, 600, 900, 900])
        XCTAssertEqual(try storedRecord(of: entry).stalledRequest, true, "the wait records that it came from a stall")
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 5)
    }

    /// A record of a row whose last Photos request stalled, due now.
    private var stalledWait: String {
        BackupIssueRecord(
            kind: .unknown, detail: BackupItemOutcome.sourceUnavailableDetail,
            nextAttemptAt: clock.now.addingTimeInterval(-60), automaticRetryAttempt: 1, stalledRequest: true
        ).persistedValue
    }

    /// Runs one eligible-only pass and stops it when it has not ended by itself within `timeout`. Returns whether it
    /// ended by itself, so a pass that would cycle through stalled photos forever fails instead of hanging.
    private func eligiblePassEndsByItself(_ runner: BackupSyncRunner, timeout: Duration = .seconds(20)) async -> Bool {
        let ended = StartSignal()
        let pass = Task {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            ended.mark()
        }
        let endedByItself = await pollUntil(timeout: timeout) { ended.isStarted }
        if !endedByItself { await runner.stop() }
        await pass.value
        return endedByItself
    }

    /// Six photos whose Photos requests stall must not keep an older photo waiting: while other photos wait, a pass
    /// takes one of them, and the others return to the queue without an attempt (#1674).
    func testSixStalledPhotosDoNotKeepAnOlderPhotoWaiting() async throws {
        let normal = seedEntry("normal.jpg", ageSeconds: 600)
        let stalled = (1...6).map {
            seedEntry("stalled-\($0).heic", revisionOffset: Int64($0) * 1_000_000, lastError: stalledWait)
        }
        let stalling = StallingPhotoKitResolver(inner: resolver, stalled: Set(stalled.map(\.source.identifier)))
        let runner = makeRunner(
            resolver: stalling, retry: BackupRetryPolicy(),
            resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()))

        let endedByItself = await eligiblePassEndsByItself(runner)

        XCTAssertTrue(endedByItself, "the pass does not cycle through the stalled photos forever")
        XCTAssertEqual(state(of: normal), .completed, "the older photo uploads in the first pass")
        let order = stalling.resolveOrder
        // The six stalled photos are newer and are claimed first; only one of them runs before the older photo.
        let normalIndex = try XCTUnwrap(order.firstIndex(of: normal.source.identifier), "order \(order)")
        XCTAssertLessThanOrEqual(normalIndex, 1, "order \(order)")
        XCTAssertEqual(stalling.peakConcurrentResolves, 1)
        for entry in stalled {
            let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(row.state, .discovered, "a stalled photo waits; nothing uploads without its resource")
            XCTAssertEqual(row.attempts, 0, "neither a stall nor a skip uses up an attempt")
            XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.stalledRequest, true)
        }
    }

    /// A stalled photo that a pass skips while other photos wait waits its stall wait once more, with the same count,
    /// so it does not take a slot again at once (#1674).
    func testASkippedStalledPhotoWaitsItsStallWaitAgainWithTheSameCount() async throws {
        let normal = seedEntry("normal.jpg", ageSeconds: 600)
        let wait = stalledWait
        let first = seedEntry("first.heic", revisionOffset: 2_000_000, lastError: wait)
        let skipped = seedEntry("skipped.heic", revisionOffset: 1_000_000, lastError: wait)
        let stalling = StallingPhotoKitResolver(
            inner: resolver, stalled: [first.source.identifier, skipped.source.identifier])
        let runner = makeRunner(
            resolver: stalling, retry: BackupRetryPolicy(), throttle: BackupThrottlePolicy(baseConcurrency: 1),
            resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()))
        let started = clock.now

        let endedByItself = await eligiblePassEndsByItself(runner)

        XCTAssertTrue(endedByItself)
        XCTAssertEqual(state(of: normal), .completed)
        XCTAssertEqual(stalling.stalledResolveCount(of: first.source.identifier), 1)
        XCTAssertEqual(stalling.stalledResolveCount(of: skipped.source.identifier), 0, "the second stalled photo waits")
        let row = try XCTUnwrap(queueStore.entry(for: skipped.source, revision: skipped.revision))
        XCTAssertEqual(row.attempts, 0)
        var expected = try XCTUnwrap(BackupIssueRecord.decode(wait))
        expected.nextAttemptAt = started.addingTimeInterval(300)
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError), expected, "the same count, five more minutes")
        XCTAssertEqual(row.updatedAt, started.addingTimeInterval(300))
    }

    /// Without other photos, stalled photos still each get their turn: a pass takes one while another waits, and the
    /// last one when nothing else is runnable; a later pass takes the skipped one after its wait (#1674).
    func testOnlyStalledPhotosEachGetTheirTurn() async throws {
        let stalled = (1...3).map {
            seedEntry("only-\($0).heic", revisionOffset: Int64($0) * 1_000_000, lastError: stalledWait)
        }
        let ids = stalled.map(\.source.identifier)
        let stalling = StallingPhotoKitResolver(inner: resolver, stalled: Set(ids))
        let runner = makeRunner(
            resolver: stalling, retry: BackupRetryPolicy(), throttle: BackupThrottlePolicy(baseConcurrency: 1),
            resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()))

        let firstEnded = await eligiblePassEndsByItself(runner)
        // Newest first: the newest runs, the middle one waits for a later pass, the oldest has nothing behind it.
        XCTAssertTrue(firstEnded)
        XCTAssertEqual(ids.map { stalling.stalledResolveCount(of: $0) }, [1, 0, 1])
        // The skipped one waits five minutes; the two that ran wait ten.
        clock.advance(by: 301)
        let secondEnded = await eligiblePassEndsByItself(runner)
        XCTAssertTrue(secondEnded)
        XCTAssertEqual(ids.map { stalling.stalledResolveCount(of: $0) }, [1, 1, 1], "every stalled photo had its turn")
    }

    /// The limit applies only while other photos wait: two stalled photos alone both run in one pass (#1674).
    func testTwoStalledPhotosAloneBothRunInOnePass() async throws {
        let stalled = (1...2).map {
            seedEntry("alone-\($0).heic", revisionOffset: Int64($0) * 1_000_000, lastError: stalledWait)
        }
        let stalling = StallingPhotoKitResolver(inner: resolver, stalled: Set(stalled.map(\.source.identifier)))
        let runner = makeRunner(
            resolver: stalling, retry: BackupRetryPolicy(), throttle: BackupThrottlePolicy(baseConcurrency: 1),
            resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()))

        let endedByItself = await eligiblePassEndsByItself(runner)

        XCTAssertTrue(endedByItself)
        XCTAssertEqual(stalling.stalledResolveCount, 2)
    }

    /// A recovered photo leaves the next stalled photo its turn when only a grace-deferred video remains.
    func testAfterAStalledPhotoUploadsTheNextStalledPhotoRunsInTheSamePass() async throws {
        let video = seedEntry(
            "held.mov", ageSeconds: 900,
            source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "held"))
        let recovered = seedEntry("recovered.heic", ageSeconds: 600, lastError: stalledWait)
        let still = seedEntry("still.heic", lastError: stalledWait)
        let stalling = StallingPhotoKitResolver(inner: resolver, stalled: [still.source.identifier])
        let identity = FakeIdentityResolver()
        let runner = makeRunner(
            identityResolver: identity, resolver: stalling, retry: BackupRetryPolicy(),
            throttle: BackupThrottlePolicy(baseConcurrency: 1),
            resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()),
            throttleInputs: Self.inBackground,
            isStandaloneVideo: { $0 == video.source },
            primeLookahead: (window: 1, cadence: 1))

        _ = await runner.runUntilDrained(mode: .eligibleOnly, isInShortGrace: { true })

        XCTAssertEqual(
            identity.primedFilenames, [["held.mov"], ["recovered.heic"], ["still.heic"]],
            "the first prime can see the video, then the deferred video leaves room for both photos")
        XCTAssertEqual(stalling.resolveOrder, [recovered.source.identifier, still.source.identifier])
        XCTAssertEqual(state(of: recovered), .completed)
        XCTAssertEqual(stalling.stalledResolveCount(of: still.source.identifier), 1)
        XCTAssertEqual(try queueStore.entry(for: video.source, revision: video.revision), video)
    }

    /// Each pass may take one stalled photo again: the limit starts over with every pass (#1674).
    func testEachPassMayTakeOneStalledPhotoAgain() async throws {
        let first = seedEntry("first.heic", lastError: stalledWait)
        // Due only after the first pass.
        let second = seedEntry("second.heic", ageSeconds: -100, revisionOffset: 1_000_000, lastError: stalledWait)
        let later = seedEntry("later.jpg", ageSeconds: -100)
        let stalling = StallingPhotoKitResolver(
            inner: resolver, stalled: [first.source.identifier, second.source.identifier])
        let runner = makeRunner(
            resolver: stalling, retry: BackupRetryPolicy(), throttle: BackupThrottlePolicy(baseConcurrency: 1),
            resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()))

        let firstEnded = await eligiblePassEndsByItself(runner)
        XCTAssertTrue(firstEnded)
        XCTAssertEqual(stalling.stalledResolveCount(of: first.source.identifier), 1)
        clock.advance(by: 101)
        let secondEnded = await eligiblePassEndsByItself(runner)

        XCTAssertTrue(secondEnded)
        XCTAssertEqual(
            stalling.stalledResolveCount(of: second.source.identifier), 1,
            "the next pass takes the first stalled photo it claims, also while another photo waits")
        XCTAssertEqual(state(of: later), .completed)
    }

    /// A folder file that the pass may not claim (its folder is not reachable) is no other work: the next stalled photo
    /// runs (#1674).
    func testAFolderFileThatThePassMayNotClaimDoesNotHoldBackAStalledPhoto() async throws {
        let newer = seedEntry("s-newer.heic", revisionOffset: 1_000_000, lastError: stalledWait)
        let older = seedEntry("s-older.heic", lastError: stalledWait)
        let unreachable = seedEntry("g/file.jpg")
        let stalling = StallingPhotoKitResolver(
            inner: resolver, stalled: [newer.source.identifier, older.source.identifier])
        stalling.claimFilter = BackupFileClaimFilter(
            presentRoots: ["/backup/s-"], readableRoots: ["/backup/g/"], registeredRoots: ["/backup/g/"],
            blockedRoots: [])
        let runner = makeRunner(
            resolver: stalling, retry: BackupRetryPolicy(), throttle: BackupThrottlePolicy(baseConcurrency: 1),
            resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()))

        let endedByItself = await eligiblePassEndsByItself(runner)

        XCTAssertTrue(endedByItself)
        XCTAssertEqual(stalling.stalledResolveCount, 2, "nothing else that the pass may claim waits")
        XCTAssertFalse(stalling.resolveOrder.contains(unreachable.source.identifier), "the folder file is not claimed")
        XCTAssertEqual(state(of: unreachable), .discovered)
    }

    /// The check of a dismissed photo counts its failed reads in its own record; they lengthen its no-progress bound,
    /// so a photo whose first byte takes 70 seconds passes its check on the next try (#1674).
    func testTheCheckOfADismissedPhotoGetsTheLongerBoundOnItsNextTry() async throws {
        let entry = seedLibraryEntry("IMG_1674.HEIC")
        let reason = BackupIssueRecord(kind: .sourceMissing, detail: "backup.issue_source_missing").persistedValue
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0, lastError: reason,
                updatedAt: clock.now.addingTimeInterval(-60)))
        let firstTry = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertTrue(firstTry.isDismissedSourceRecheck)
        XCTAssertEqual(BackupSyncRunner.photosWaits(of: firstTry), 0)
        let stalling = StallingPhotoKitResolver(inner: resolver, stalled: entry.source.identifier)
        _ = await makeRunner(resolver: stalling, retry: BackupRetryPolicy()).runUntilDrained(mode: .eligibleOnly)
        let secondTry = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertTrue(secondTry.isDismissedSourceRecheck, "the check keeps the dismissal")
        XCTAssertEqual(BackupSyncRunner.photosWaits(of: secondTry), 1)

        // A read whose first byte comes after 70 seconds: cut on the first try, received on the next.
        let cancellations = RequestCancellations()
        let uptime = ManualUptime()
        var results: [String] = []
        for (index, row) in [firstTry, secondTry].enumerated() {
            let received = ReceivedBytes()
            do {
                try await PhotoLibraryResourceResolver.requestData(
                    for: PHAssetResource(), networkAccessAllowed: true,
                    progressGate: PhotoLibraryResourceResolver.FractionProgressGate { _ in },
                    photosWaits: BackupSyncRunner.photosWaits(of: row),
                    seam: PhotoLibraryNotLocalResourceBoundTests.firstByteSeam(
                        id: PHAssetResourceDataRequestID(90 + index), after: 70, clock: uptime,
                        cancellations: cancellations)
                ) { received.append($0) }
                results.append(received.value == Data([7]) ? "received" : "empty")
            } catch is PhotoLibraryResourceResolver.NotLocalResourceNoProgressError {
                results.append("stalled")
            }
        }
        XCTAssertEqual(results, ["stalled", "received"])
    }

    /// The photo library resolver lengthens its no-progress bound with the row's stored Photos waits; other waits do
    /// not count (#1674).
    func testThePhotosWaitsOfARowComeFromItsStoredPhotosWait() throws {
        let photos = BackupIssueRecord(
            kind: .unknown, detail: BackupItemOutcome.sourceUnavailableDetail, automaticRetryAttempt: 2)
        let waiting = seedEntry("waiting.heic", lastError: photos.persistedValue)
        let network = seedEntry(
            "network.heic",
            lastError: BackupIssueRecord(kind: .network, detail: "offline", automaticRetryAttempt: 3).persistedValue)
        let fresh = seedEntry("fresh.heic")
        XCTAssertEqual(BackupSyncRunner.photosWaits(of: waiting), 2)
        XCTAssertEqual(BackupSyncRunner.photosWaits(of: network), 0)
        XCTAssertEqual(BackupSyncRunner.photosWaits(of: fresh), 0)
    }

    /// The copy for upload of a photo whose Photos request stalls waits like a stalled check, without an attempt and
    /// without an upload (#1674).
    func testAStalledCopyForUploadWaitsFiveMinutesWithoutAnAttempt() async throws {
        let entry = seedEntry("copy.heic")
        let id = entry.source.identifier
        resolver.setDeferredMaterialization(for: id)
        resolver.setCopyFailure(UploadError.sourceUnavailable("copy.heic", stalledRequest: true), times: 1, for: id)

        _ = await makeRunner(retry: BackupRetryPolicy()).runUntilDrained(mode: .eligibleOnly)

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.attempts, 0)
        let issue = try storedRecord(of: entry)
        XCTAssertEqual(issue.detail, BackupItemOutcome.sourceUnavailableDetail)
        XCTAssertEqual(issue.nextAttemptAt, clock.now.addingTimeInterval(300))
        XCTAssertEqual(resolver.materializeCount(for: id), 1)
        XCTAssertTrue(uploader.requests.isEmpty, "nothing uploads without the resource")
    }

    /// A secondary whose Photos request stalled decides the row's wait, also when a later secondary fails with a
    /// regular Photos wait (#1674).
    func testAStalledSecondaryDecidesTheWaitEvenWhenALaterOneFailsOtherwise() async throws {
        let entry = seedEntry("live.heic")
        let id = entry.source.identifier
        resolver.setSecondaries(["live.mov", "Adjustments.plist"], for: id)
        resolver.setSecondaryResource(.photoKit(role: "adjustmentData", ordinal: 0), forName: "Adjustments.plist")
        resolver.setDeferredSecondary("live.mov", of: id)
        resolver.setDeferredSecondary("Adjustments.plist", of: id)
        resolver.setCopyFailure(
            UploadError.sourceUnavailable("live.mov", stalledRequest: true), times: 1, for: "\(id)#live.mov")
        resolver.setCopyFailure(
            UploadError.sourceUnavailable("Adjustments.plist"), times: 1, for: "\(id)#Adjustments.plist")

        _ = await makeRunner(retry: BackupRetryPolicy()).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(resolver.materializeCount(for: "\(id)#live.mov"), 1)
        XCTAssertEqual(resolver.materializeCount(for: "\(id)#Adjustments.plist"), 1, "the later secondary ran")
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.attempts, 0)
        let issue = try storedRecord(of: entry)
        XCTAssertEqual(issue.detail, BackupItemOutcome.sourceUnavailableDetail)
        XCTAssertEqual(issue.nextAttemptAt, clock.now.addingTimeInterval(300), "the stall wait, not one second")
    }

    /// The check of a photo that the person dismissed waits five minutes after a stalled Photos request, like a row,
    /// and keeps its dismissal (#1674).
    func testAStalledCheckOfADismissedPhotoWaitsFiveMinutes() async throws {
        let entry = seedLibraryEntry("IMG_1674.HEIC")
        let reason = BackupIssueRecord(kind: .sourceMissing, detail: "backup.issue_source_missing").persistedValue
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0, lastError: reason,
                updatedAt: clock.now.addingTimeInterval(-60)))
        resolver.set(
            .failure(UploadError.sourceUnavailable("IMG_1674.HEIC", stalledRequest: true), times: 1),
            for: entry.source.identifier)

        _ = await makeRunner(retry: BackupRetryPolicy()).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 1)
        let kept = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertTrue(kept.isDismissedSourceRecheck, "the dismissed photo keeps its check")
        XCTAssertEqual(BackupIssueRecord.decode(kept.lastError)?.kind, .sourceMissing)
        XCTAssertEqual(kept.updatedAt, clock.now.addingTimeInterval(300))
    }

    /// A wait for iCloud keeps the moment it began while it continues, so the backup can tell a wait that never ends.
    /// The retries and their dates are unchanged.
    func testAWaitForICloudKeepsTheMomentItBegan() async throws {
        let entry = seedEntry("long-cloud.heic")
        resolver.set(
            .failure(photoKitFailure(.networkAccessRequired, for: "long-cloud.heic"), times: 3),
            for: entry.source.identifier)
        let began = clock.now
        let runner = makeRunner()
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let first = try storedRecord(of: entry)
        XCTAssertEqual(first.waitingSince, began)

        clock.advance(by: 3_600)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let second = try storedRecord(of: entry)
        XCTAssertEqual(second.automaticRetryAttempt, 2, "the second wait of the same kind")
        XCTAssertEqual(second.waitingSince, began, "a continuing wait keeps its start")
        XCTAssertNotEqual(second.nextAttemptAt, first.nextAttemptAt)
    }

    /// A temporary Proton failure keeps the moment its wait began.
    func testATemporaryProtonWaitKeepsTheMomentItBegan() async throws {
        let entry = seedEntry("busy.jpg")
        let busy = MockUploader(
            workDuration: .milliseconds(1), deliverProgress: false, serviceFailures: ["busy.jpg": 3])
        let began = clock.now
        let runner = makeRunner(uploader: busy)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let first = try storedRecord(of: entry)
        XCTAssertEqual(first.kind, .remoteService)
        XCTAssertEqual(first.waitingSince, began)

        clock.advance(by: 3_600)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let second = try storedRecord(of: entry)
        XCTAssertEqual(second.automaticRetryAttempt, 2)
        XCTAssertEqual(second.waitingSince, began)
    }

    private var weekOld: Date { clock.now.addingTimeInterval(-8 * 24 * 3600) }

    /// A wait for the original is another wait than one for iCloud: its start must not carry over.
    func testAWeekOldWaitForTheOriginalDoesNotCarryIntoAnICloudWait() async throws {
        let earlier = BackupIssueRecord(
            kind: .unknown, detail: "backup.issue_waiting_original", automaticRetryAttempt: 3, waitingSince: weekOld)
        let entry = seedEntry("moved.heic", lastError: earlier.persistedValue)
        resolver.set(
            .failure(photoKitFailure(.networkAccessRequired, for: "moved.heic"), times: 1),
            for: entry.source.identifier)
        let began = clock.now
        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        let stored = try storedRecord(of: entry)
        XCTAssertEqual(stored.detail, BackupItemOutcome.sourceUnavailableDetail)
        XCTAssertEqual(stored.waitingSince, began)
    }

    func testAWeekOldICloudWaitDoesNotCarryIntoAWaitForTheOriginalAndThatWaitKeepsItsOwnStart() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness, keepsOriginal: false)
        let earlier = BackupIssueRecord(
            kind: .unknown, detail: BackupItemOutcome.sourceUnavailableDetail, automaticRetryAttempt: 2,
            waitingSince: weekOld)
        XCTAssertTrue(
            queueStore.updateState(
                source: edited.source, revision: edited.revision, state: .discovered, attempts: 0,
                lastError: earlier.persistedValue, updatedAt: clock.now.addingTimeInterval(-60)))
        let began = clock.now
        let runner = makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let first = try storedRecord(of: edited)
        XCTAssertEqual(first.detail, "backup.issue_waiting_original")
        XCTAssertEqual(first.waitingSince, began)

        clock.advance(by: 3_600)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let second = try storedRecord(of: edited)
        XCTAssertEqual(second.detail, "backup.issue_waiting_original")
        XCTAssertEqual(second.waitingSince, began, "the same wait keeps its start")
        clock.advance(by: BackupItemOutcome.longWaitThreshold)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: edited), .failed)
        XCTAssertEqual(try storedRecord(of: edited).waitingSince, began)
        XCTAssertFalse(harness.journal.entry(for: edited.source).allSuperseded.isEmpty)
    }

    /// Only a temporary Proton wait continues a Proton wait: a lost connection and an item retry of another error do not.
    func testAProtonWaitDoesNotTakeTheStartOfAnotherWait() async throws {
        let lostConnection = BackupIssueRecord(
            kind: .network, detail: "offline", automaticRetryAttempt: 2, waitingSince: weekOld)
        let afterNetwork = seedEntry("after-network.jpg", lastError: lostConnection.persistedValue)
        let afterLocal = seedEntry(
            "after-local.jpg",
            lastError: BackupIssueRecord(kind: .remoteService, detail: "local", waitingSince: weekOld).persistedValue)
        let busy = MockUploader(
            workDuration: .milliseconds(1), deliverProgress: false,
            serviceFailures: ["after-network.jpg": 10, "after-local.jpg": 10])
        let began = clock.now
        // One photo at a time: a free slot would pick up the failed photo again inside the same pass, because the test
        // clock makes its wait due at once, and a loaded runner can repeat that until the photo uploads and its wait ends.
        _ = await makeRunner(uploader: busy, throttle: BackupThrottlePolicy(baseConcurrency: 1))
            .runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(busy.requests.count, 2, "each photo tries once in this pass")
        for entry in [afterNetwork, afterLocal] {
            let stored = try storedRecord(of: entry)
            XCTAssertEqual(stored.kind, .remoteService, entry.originalFilename)
            // The Proton wait starts with its own first failure in this pass, never at the start of the earlier wait.
            let start = try XCTUnwrap(stored.waitingSince, entry.originalFilename)
            XCTAssertGreaterThanOrEqual(start, began, entry.originalFilename)
        }
    }

    /// A photo that fails while another photo still uploads is claimed again in the same pass, because a free slot
    /// takes the next due row. Its wait record then continues the first failure: the same start, the next ordinal.
    func testAFailedPhotoThatIsClaimedAgainWhileAnotherUploadsKeepsTheStartOfItsWait() async throws {
        let failing = seedEntry("failing.jpg", ageSeconds: 600)
        let other = seedEntry("other.jpg")
        let uploads = FailingNextToAHeldUpload(failing: "failing.jpg")
        let began = clock.now
        let progress = await makeRunner(uploader: uploads).runUntilDrained(mode: .eligibleOnly)

        let attempts = uploads.failures
        XCTAssertGreaterThanOrEqual(attempts, 2, "the failed photo is claimed again while the other photo is held")
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(state(of: other), .completed)
        XCTAssertEqual(state(of: failing), .discovered, "a temporary Proton failure keeps the photo in the queue")
        let stored = try storedRecord(of: failing)
        XCTAssertEqual(stored.kind, .remoteService)
        XCTAssertEqual(stored.waitingSince, began, "the second failure continues the wait of the first one")
        XCTAssertEqual(stored.automaticRetryAttempt, attempts, "each failure of the pass counts as one wait")
    }

    func testALostConnectionStoresNoWaitStartAfterAProtonWait() async throws {
        let earlier = BackupIssueRecord(
            kind: .remoteService, detail: "busy", automaticRetryAttempt: 2, waitingSince: weekOld)
        let entry = seedEntry("now-offline.jpg", lastError: earlier.persistedValue)
        let offline = MockUploader(
            workDuration: .milliseconds(1), deliverProgress: false, networkFailures: ["now-offline.jpg": 1])
        _ = await makeRunner(uploader: offline).runUntilDrained(mode: .eligibleOnly)
        let stored = try storedRecord(of: entry)
        XCTAssertEqual(stored.kind, .network)
        XCTAssertNil(stored.waitingSince, "a lost connection has its own waiting line")
    }

    /// An interruption does not end a wait for iCloud, so a photo that is interrupted again and again still reaches a week.
    func testAnInterruptionKeepsTheStartOfAWaitForICloud() async throws {
        let entry = seedEntry("cloud-interrupted.heic")
        let failure = photoKitFailure(.networkAccessRequired, for: "cloud-interrupted.heic")
        resolver.set(.failure(failure, times: 1), for: entry.source.identifier)
        let began = clock.now
        // Delays above the 30-second floor, so the pause of a first interruption differs from a later wait's pause.
        let retry = BackupRetryPolicy(baseDelay: 60, maxDelay: 900, maxAttempts: 4)
        let runner = makeRunner(retry: retry)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try storedRecord(of: entry).waitingSince, began)

        clock.advance(by: 3_600)
        resolver.set(.failure(CancellationError(), times: 1), for: entry.source.identifier)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        try await runner.checkCancellation()
        let interrupted = try storedRecord(of: entry)
        XCTAssertEqual(interrupted.waitingSince, began, "the interruption keeps the start")
        XCTAssertEqual(interrupted.detail, BackupItemOutcome.sourceUnavailableDetail)
        XCTAssertEqual(
            try XCTUnwrap(interrupted.nextAttemptAt).timeIntervalSince(clock.now), retry.delay(afterAttempts: 1),
            "the wait pauses like any first interruption")

        clock.advance(by: 3_600)
        resolver.set(.failure(failure, times: 1), for: entry.source.identifier)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let waiting = try storedRecord(of: entry)
        XCTAssertEqual(waiting.waitingSince, began)
        let aWeekLater = began.addingTimeInterval(7 * 24 * 3600)
        XCTAssertTrue(BackupItemOutcome.isLongWait(state: .discovered, record: waiting, now: aWeekLater))
    }

    func testAPhotoThatPhotosReportsMissingIsCheckedAgainHoursLaterAndBacksUp() async throws {
        let entry = seedEntry("interrupted.heic")
        resolver.set(
            .failure(photoKitFailure(.missingResource, for: "interrupted.heic"), times: 2), for: entry.source.identifier
        )
        let runner = makeRunner()

        for (checks, wait) in [(1, 3600.0), (2, 7200)] {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            let row = try XCTUnwrap(
                try queueStore.entry(for: entry.source, revision: entry.revision),
                "a short iCloud fault must not drop the photo from the backup")
            XCTAssertEqual(row.state, .discovered)
            XCTAssertEqual(row.attempts, 0)
            let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
            XCTAssertEqual(issue.kind, .unknown)
            XCTAssertEqual(issue.detail, BackupItemOutcome.sourceReportedMissingDetail)
            XCTAssertEqual(issue.automaticRetryAttempt, checks)
            XCTAssertEqual(row.updatedAt.timeIntervalSince(clock.now), wait, accuracy: 0.001)
            XCTAssertEqual(BackupFailedItem(entry: row).reason, L10n.string("backup.issue_source_unavailable"))
            XCTAssertEqual(BackupFailedItem(entry: row).category, .automatic)
            clock.advance(by: wait)
        }
        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 3)
        XCTAssertEqual(uploader.requests.count, 1)
    }

    func testAPhotoThatStaysMissingLeavesTheBackupAfterThreeChecks() async throws {
        let entry = seedEntry("gone.heic")
        resolver.set(
            .failure(photoKitFailure(.missingResource, for: "gone.heic"), times: 10), for: entry.source.identifier)
        let runner = makeRunner()

        for wait in [3600.0, 7200, 14_400] {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            XCTAssertNotNil(try queueStore.entry(for: entry.source, revision: entry.revision))
            clock.advance(by: wait)
        }
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.state, .sourceMissing)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 4)
        XCTAssertEqual(progress.needsAttention, 1)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testBackUpNowDoesNotUseUpTheChecksOfAPhotoThatPhotosReportsMissing() async throws {
        let entry = seedEntry("interrupted.heic")
        let missing = photoKitFailure(.missingResource, for: "interrupted.heic")
        resolver.set(.failure(missing, times: 10), for: entry.source.identifier)
        let runner = makeRunner()
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let planned = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision)).updatedAt

        // The person taps Back Up Now three times during the same iCloud fault.
        for _ in 0..<3 {
            clock.advance(by: 60)
            _ = await runner.makeRetryableWorkEligibleNow()
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
        }

        let row = try XCTUnwrap(
            try queueStore.entry(for: entry.source, revision: entry.revision),
            "only checks hours apart remove the photo")
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 4)
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.automaticRetryAttempt, 1)
        XCTAssertEqual(row.updatedAt, planned, "the planned check keeps its time")
    }

    // MARK: - A Live Photo video that Photos reports missing

    /// The note of a photo that backed up without the Live Photo video that Photos reported missing.
    private var missingPairedVideoRecord: BackupIssueRecord {
        BackupIssueRecord(
            kind: .sourceMissing, detail: BackupItemOutcome.sourceReportedMissingDetail, automaticRetryAttempt: 3)
    }

    /// A photo library backup runner: it may leave out a missing Live Photo video and a missing edit recipe, and it
    /// holds the edit journal.
    private func omittingRunner(
        _ harness: ReplacementHarness, uploader: (any PhotoUploading)? = nil,
        queue: UploadBackupSyncQueueManifestStore? = nil
    ) -> BackupSyncRunner {
        makeRunner(
            uploader: uploader, identityResolver: harness.pipeline, editReplacement: harness.replacement, queue: queue,
            leavesOutMissingLivePhotoVideos: true, leavesOutMissingEditRecipes: true)
    }

    /// An unedited Live Photo whose video Photos reports missing on every check.
    private func seedUneditedLivePhotoWithMissingVideo(_ name: String = "live.heic") -> UploadBackupSyncQueueEntry {
        let entry = seedEntry(name)
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        resolver.setPairedVideoReportedMissing("live.mov", for: entry.source.identifier)
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: entry.source.identifier)
        return entry
    }

    /// Runs the three checks, one, two, and four hours apart, that a row whose file Photos reports missing waits.
    /// Afterwards the last check is due.
    private func runReportedMissingChecks(
        _ runner: BackupSyncRunner, for entry: UploadBackupSyncQueueEntry,
        in queue: UploadBackupSyncQueueManifestStore? = nil
    ) async throws {
        let queue = queue ?? queueStore!
        for (checks, wait) in [(1, 3600.0), (2, 7200), (3, 14_400)] {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            let row = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(row.state, .discovered)
            let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
            XCTAssertEqual(issue.detail, BackupItemOutcome.sourceReportedMissingDetail)
            XCTAssertEqual(issue.automaticRetryAttempt, checks)
            clock.advance(by: wait)
        }
    }

    /// Runs the checks and the last pass, then expects the end of a missing photo: no new upload and no trash call.
    private func assertKeepsTheEndOfAMissingPhoto(
        _ entry: UploadBackupSyncQueueEntry, runner: BackupSyncRunner, omissionAllowed: Bool = true,
        harness: ReplacementHarness? = nil, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let uploads = uploader.requests.count
        try await runReportedMissingChecks(runner, for: entry)
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(
            Array(resolver.omissionRequests(for: entry.source.identifier).suffix(4)),
            [false, false, false, omissionAllowed], file: file, line: line)
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision), file: file, line: line)
        XCTAssertEqual(row.state, .sourceMissing, file: file, line: line)
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError), missingPairedVideoRecord, file: file, line: line)
        XCTAssertEqual(progress.needsAttention, 1, file: file, line: line)
        XCTAssertEqual(uploader.requests.count, uploads, "nothing uploads", file: file, line: line)
        if let harness {
            XCTAssertTrue(harness.remote.trashCalls.isEmpty, "nothing moves to the trash", file: file, line: line)
        }
    }

    /// Backs up a Live Photo whose video Photos reports missing on every check, through the real queue, duplicate
    /// pipeline, and edit replacement. Returns the queue with its own diagnostics trail.
    private func backUpLivePhotoWithoutItsMissingVideo() async throws -> (
        entry: UploadBackupSyncQueueEntry, queue: UploadBackupSyncQueueManifestStore, trail: SupportEventTrail,
        runner: BackupSyncRunner
    ) {
        let trail = SupportEventTrail()
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: tempDir.appendingPathComponent("missing-video-queue.sqlite"), supportTrail: trail))
        let entry = seedUneditedLivePhotoWithMissingVideo()
        XCTAssertTrue(queue.upsert(entry))
        let harness = try makeReplacementHarness()
        let runner = omittingRunner(harness, queue: queue)
        try await runReportedMissingChecks(runner, for: entry, in: queue)
        XCTAssertTrue(uploader.requests.isEmpty, "nothing uploads while Photos can still deliver the video")
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(progress.needsAttention, 0)
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertTrue(harness.remote.trashCalls.isEmpty)
        return (entry, queue, trail, runner)
    }

    func testALivePhotoWhoseVideoPhotosStillReportsMissingAfterItsChecksBacksUpAsAPlainPhoto() async throws {
        let (entry, queue, trail, _) = try await backUpLivePhotoWithoutItsMissingVideo()
        defer { queue.close() }

        XCTAssertEqual(
            resolver.omissionRequests(for: entry.source.identifier), [false, false, false, true],
            "only the check that ends the row may leave the video out")
        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic"], "the still uploads once, without its video")
        XCTAssertEqual(uploader.requests.first?.tags, [], "a photo without its video carries no Live Photo tag")
        let row = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .completed)
        XCTAssertEqual(
            BackupIssueRecord.decode(row.lastError), missingPairedVideoRecord,
            "diagnostics keep why the video is missing")
        let record = try XCTUnwrap(
            stateStore.record(for: entry.source, revision: UploadBackupRevision(date: resolver.defaultModified)))
        XCTAssertTrue(record.isComplete)
        XCTAssertEqual(record.resourceCount, 2, "the backup record keeps the plan of the photo")
        let events = trail.export(hashingWith: SupportReportIdentifierHasher()).events
        XCTAssertEqual(events.last?.kind, .backupRowCompleted)
        XCTAssertEqual(events.last?.reason, .sourceMissing)
    }

    func testAPlainPhotoBackupOfAMissingVideoStaysCompletedAndOutOfNeedsAttention() async throws {
        let (entry, queue, _, runner) = try await backUpLivePhotoWithoutItsMissingVideo()
        defer { queue.close() }
        let settled = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))

        // A library scan offers the photo again, and a later pass recovers stale rows first.
        XCTAssertTrue(queue.upsert(entry))
        let scan = try await UploadBackupSyncEngine(
            preflight: preflight, queue: queue, now: { [clock] in clock!.now }
        ).enqueue(
            UploadBackupAssetCandidate(
                snapshot: UploadBackupAssetSnapshot(
                    source: entry.source, revision: entry.revision,
                    editRevision: .revision(UploadBackupRevision(rawValue: 7)), resourceCount: 2),
                originalFilename: entry.originalFilename, byteCount: entry.byteCount))
        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(scan.alreadyBackedUp, 1)
        let row = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .completed)
        XCTAssertEqual(row.lastError, settled.lastError)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 4, "the backed-up photo is not read again")
        XCTAssertEqual(uploader.requests.count, 1)
        var listed: [UploadBackupSyncQueueEntry] = []
        try queue.decisionForEachProblemEntry {
            listed.append($0)
            return true
        }
        XCTAssertTrue(listed.isEmpty, "Needs Attention lists nothing")
        let summary = queue.summary()!
        XCTAssertEqual(summary.uploaded, 1)
        XCTAssertEqual(summary.sourceMissing, 0)
        XCTAssertEqual(summary.failed, 0)
        XCTAssertEqual(summary.dismissedFailures, 0)
        XCTAssertEqual(summary.pendingSourceRechecks, 0)
        XCTAssertEqual(summary.total, 1)
        XCTAssertFalse(row.isDismissedSourceRecheck)
    }

    func testBackUpNowBeforeTheLastPlannedCheckKeepsTheVideoInTheBackup() async throws {
        let entry = seedUneditedLivePhotoWithMissingVideo()
        let runner = omittingRunner(try makeReplacementHarness())
        for wait in [3600.0, 7200] {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            clock.advance(by: wait)
        }
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let planned = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision)).updatedAt

        // The person taps Back Up Now an hour before the planned last check.
        clock.advance(by: 3600)
        _ = await runner.makeRetryableWorkEligibleNow()
        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(resolver.omissionRequests(for: entry.source.identifier), [false, false, false, false])
        XCTAssertTrue(uploader.requests.isEmpty)
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.updatedAt, planned, "the planned check keeps its time")
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.automaticRetryAttempt, 3)

        clock.advance(by: planned.timeIntervalSince(clock.now))
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic"])
    }

    func testAMissingMainPhotoKeepsTodaysEndAlsoWhenItsVideoIsMissingToo() async throws {
        let entry = seedUneditedLivePhotoWithMissingVideo()
        resolver.set(
            .failure(photoKitFailure(.missingResource, for: "live.heic"), times: 10), for: entry.source.identifier)

        try await assertKeepsTheEndOfAMissingPhoto(entry, runner: omittingRunner(try makeReplacementHarness()))
    }

    func testAfterAReinstallAStillThatProtonHoldsKeepsTodaysEndWhenItsVideoIsMissing() async throws {
        // A new install has no local backup record; the library scan queues the photo again.
        let source = UploadSourceIdentity.file(URL(fileURLWithPath: "/backup/live.heic"))
        let revision = UploadBackupRevision(date: resolver.defaultModified)
        let scan = try await UploadBackupSyncEngine(
            preflight: preflight, queue: queueStore, now: { [clock] in clock!.now }
        ).enqueue(
            UploadBackupAssetCandidate(
                snapshot: UploadBackupAssetSnapshot(
                    source: source, revision: revision, editRevision: .revision(UploadBackupRevision(rawValue: 7)),
                    resourceCount: 2),
                originalFilename: "live.heic", byteCount: 4))
        XCTAssertEqual(scan.queuedForWork, 1)
        let entry = try XCTUnwrap(queueStore.entry(for: source, revision: revision))
        resolver.setSecondaries(["live.mov"], for: source.identifier)
        resolver.setPairedVideoReportedMissing("live.mov", for: source.identifier)
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: source.identifier)
        let hashes = expectedHashes(id: "live.heic")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .active, linkID: "in-proton")
        ]

        // Proton holds this still, perhaps with its Live Photo tag: the read of the check shows it active. A copy
        // whose read is neither active nor in the trash waits instead (#1678).
        let harness = try makeReplacementHarness()
        harness.remote.active.insert(PhotoUID(volumeID: "vol", nodeID: "in-proton"))
        try await assertKeepsTheEndOfAMissingPhoto(entry, runner: omittingRunner(harness))
    }

    func testAStillThatThisDeviceBackedUpKeepsTodaysEndWhenItsVideoIsMissing() async throws {
        // This device backed up the still before; a later revision of the photo finds it in the manifest.
        let harness = try makeReplacementHarness()
        let first = seedEntry("live.heic")
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: first.source.identifier)
        _ = await omittingRunner(harness).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: first), .completed)
        // The still that this device uploaded is in the library; a state read says so.
        harness.remote.active = [testUID("live.heic")]
        let changed = resolver.defaultModified.addingTimeInterval(60)
        resolver.setModified(changed, for: first.source.identifier)
        var later = first
        later.revision = UploadBackupRevision(date: changed)
        later.state = .discovered
        XCTAssertTrue(queueStore.upsert(later))
        resolver.setSecondaries(["live.mov"], for: first.source.identifier)
        resolver.setPairedVideoReportedMissing("live.mov", for: first.source.identifier)

        try await assertKeepsTheEndOfAMissingPhoto(later, runner: omittingRunner(harness), harness: harness)
        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic"], "no second upload and no video")
    }

    func testAnEditOfALivePhotoWithAMissingVideoKeepsTodaysEndAndMovesNothingToTheTrash() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        resolver.setPairedVideoReportedMissing("IMG_1.MOV", for: edited.source.identifier)

        try await assertKeepsTheEndOfAMissingPhoto(edited, runner: omittingRunner(harness), harness: harness)
        XCTAssertTrue(harness.journal.entry(for: edited.source).allSuperseded.isEmpty)
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_1.HEIC", "IMG_1.MOV"], "the edit uploads nothing")
    }

    /// Backs up IMG_1.HEIC, unedited, with its Live Photo video, through the edit replacement.
    private func backUpUneditedLivePhoto(_ harness: ReplacementHarness) async -> UploadBackupSyncQueueEntry {
        let first = seedLibraryEntry("IMG_1.HEIC")
        resolver.setSecondaries(["IMG_1.MOV"], for: first.source.identifier)
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: first.source.identifier)
        _ = await omittingRunner(harness).runUntilDrained()
        XCTAssertEqual(state(of: first), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_1.HEIC", "IMG_1.MOV"])
        XCTAssertFalse(harness.journal.entry(for: first.source).lastUploadWasEdit, "the first upload is no edit")
        XCTAssertTrue(harness.journal.entry(for: first.source).allSuperseded.isEmpty)
        harness.remote.active = [testUID("IMG_1.HEIC")]
        return first
    }

    func testAFirstEditOfAnUneditedLivePhotoWithAMissingVideoKeepsTodaysEnd() async throws {
        let harness = try makeReplacementHarness()
        let first = await backUpUneditedLivePhoto(harness)
        // The person edits the photo: new bytes, and the original becomes a secondary of the edit.
        let id = first.source.identifier
        hasher.contentSeeds[id] = "rotated"
        resolver.setEditRevision(.unavailable, for: id)
        resolver.setSecondaries(["IMG_1.HEIC", "IMG_1.MOV"], for: id)
        resolver.setSecondaryResource(.photoKit(role: "originalPhoto", ordinal: 0), forName: "IMG_1.HEIC")
        resolver.setPairedVideoReportedMissing("IMG_1.MOV", for: id)

        try await assertKeepsTheEndOfAMissingPhoto(
            seedLibraryEntry("IMG_1.JPG", revisionOffset: 1), runner: omittingRunner(harness), harness: harness)
    }

    func testAnUndoOfAnEditWithAMissingVideoKeepsTodaysEnd() async throws {
        let harness = try makeReplacementHarness()
        let first = await backUpUneditedLivePhoto(harness)
        let id = first.source.identifier
        // The person edits the photo, and the edit with its video replaces the first upload.
        hasher.contentSeeds[id] = "rotated"
        harness.remote.active = [testUID("IMG_1.HEIC"), testUID("IMG_1.JPG")]
        resolver.setEditRevision(.unavailable, for: id)
        resolver.setSecondaries(["IMG_1.HEIC", "IMG_1.MOV"], for: id)
        resolver.setSecondaryResource(.photoKit(role: "originalPhoto", ordinal: 0), forName: "IMG_1.HEIC")
        let edited = seedLibraryEntry("IMG_1.JPG", revisionOffset: 1)
        _ = await omittingRunner(harness).runUntilDrained()
        XCTAssertEqual(state(of: edited), .completed)
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]])
        XCTAssertTrue(harness.journal.entry(for: first.source).lastUploadWasEdit)

        // Undo in Photos: the original bytes and no edit evidence, and Photos now reports the video missing.
        hasher.contentSeeds[id] = nil
        resolver.setSecondaries(["IMG_1.MOV"], for: id)
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: id)
        resolver.setPairedVideoReportedMissing("IMG_1.MOV", for: id)
        harness.remote.active = [testUID("IMG_1.JPG")]
        try await assertKeepsTheEndOfAMissingPhoto(
            seedLibraryEntry("IMG_1.HEIC", revisionOffset: 2), runner: omittingRunner(harness))
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]], "the edit keeps its video")
    }

    func testAPendingReplacementWithAMissingVideoKeepsTodaysEnd() async throws {
        let harness = try makeReplacementHarness()
        let first = await backUpUneditedLivePhoto(harness)
        // An earlier photo still waits for its replacement, and this unedited photo has other bytes.
        let id = first.source.identifier
        try harness.journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "waiting-old"), for: first.source)
        hasher.contentSeeds[id] = "other"
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 9)), for: id)
        resolver.setPairedVideoReportedMissing("IMG_1.MOV", for: id)

        try await assertKeepsTheEndOfAMissingPhoto(
            seedLibraryEntry("IMG_1.HEIC", revisionOffset: 1), runner: omittingRunner(harness), harness: harness)
    }

    func testWithoutTheEditJournalAnEditedLivePhotoWithAMissingVideoKeepsTodaysEnd() async throws {
        let entry = seedUneditedLivePhotoWithMissingVideo()
        resolver.setEditRevision(.unavailable, for: entry.source.identifier)

        // The journal file could not be read, so the backup cannot tell which earlier uploads an edit replaces.
        try await assertKeepsTheEndOfAMissingPhoto(
            entry, runner: makeRunner(editReplacement: nil, leavesOutMissingLivePhotoVideos: true))
    }

    func testAFirstCheck3303OnTheRecipeBacksUpFromOriginalAndRenderAndRecordsTheNote() async throws {
        let harness = try makeReplacementHarness()
        let entry = seedLibraryEntry("IMG_1615.HEIC")
        let id = entry.source.identifier
        // The production shape: an edited asset with edit evidence has no distinct revision, and the journal holds
        // no earlier upload of this photo.
        resolver.setSecondaries(["IMG_1615.HEIC-original", "Adjustments.plist"], for: id)
        resolver.setSecondaryResource(.photoKit(role: "originalPhoto", ordinal: 0), forName: "IMG_1615.HEIC-original")
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: id)
        resolver.setEditRevision(.unavailable, for: id)
        let notes = OmissionNoteRecorder(inner: resolver)
        let runner = makeRunner(
            identityResolver: harness.pipeline, editReplacement: harness.replacement, resolver: notes,
            leavesOutMissingLivePhotoVideos: true, leavesOutMissingEditRecipes: true)

        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(
            resolver.editRecipeOmissionRequests(for: id), [.whenMissingOnDevice],
            "the first check that the device reports the recipe missing already leaves it out")
        XCTAssertEqual(notes.recipeOmissionNotes, [true], "the resolved resource records the omission note")
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(progress.needsAttention, 0)
        XCTAssertEqual(
            uploader.requests.map(\.name), ["IMG_1615.HEIC", "IMG_1615.HEIC-original"],
            "the edited photo uploads with its original and render, without its edit recipe")
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .completed)
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError), nil, "the person sees no missing-photo record")
        XCTAssertTrue(harness.remote.trashCalls.isEmpty)
    }

    func testARecipeThatOnlyTheReadFromICloudReportsMissingKeepsItsChecksAndBacksUpOnTheLastCheck() async throws {
        let harness = try makeReplacementHarness()
        let entry = seedLibraryEntry("IMG_1615.HEIC")
        let id = entry.source.identifier
        resolver.setSecondaries(["IMG_1615.HEIC-original", "Adjustments.plist"], for: id)
        resolver.setSecondaryResource(.photoKit(role: "originalPhoto", ordinal: 0), forName: "IMG_1615.HEIC-original")
        // A download from iCloud that stops part-way reports a missing resource too, so this recipe can return.
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: id, onDevice: false)
        resolver.setEditRevision(.unavailable, for: id)
        let runner = omittingRunner(harness)

        try await runReportedMissingChecks(runner, for: entry)
        XCTAssertTrue(uploader.requests.isEmpty, "nothing uploads while iCloud could still deliver the recipe")
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(
            resolver.editRecipeOmissionRequests(for: id),
            [.whenMissingOnDevice, .whenMissingOnDevice, .whenMissingOnDevice, .whenReportedMissing])
        XCTAssertEqual(progress.uploaded, 1, "the last check leaves the recipe out, as before")
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_1615.HEIC", "IMG_1615.HEIC-original"])
        XCTAssertEqual(state(of: entry), .completed)
    }

    /// The double reads the original through the production filter (`omitsSecondary`); the PhotoKit loop of the
    /// resolver around it needs a photo library and has no package test.
    func testAnEditWhoseOriginalTheFilterKeepsMissingWaitsAndParksAsBefore() async throws {
        let harness = try makeReplacementHarness()
        let entry = seedLibraryEntry("IMG_1615.HEIC")
        let id = entry.source.identifier
        resolver.setSecondaries(["IMG_1615.HEIC-original", "Adjustments.plist"], for: id)
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: id)
        // The original of the edit is missing on the device too: the filter never leaves it out.
        resolver.setOriginalReportedMissing("IMG_1615.HEIC-original", for: id)
        resolver.setEditRevision(.unavailable, for: id)

        try await assertKeepsTheEndOfAMissingPhoto(entry, runner: omittingRunner(harness), harness: harness)

        XCTAssertEqual(
            resolver.editRecipeOmissionRequests(for: id),
            [.whenMissingOnDevice, .whenMissingOnDevice, .whenMissingOnDevice, .whenReportedMissing],
            "every check allows the recipe omission, but the missing original keeps the row's checks and its end")
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    /// The render is the primary, which the resolver reads before any secondary, outside the omission filter.
    func testAnEditWhoseRenderIsReportedMissingWaitsAndParksAsBefore() async throws {
        let harness = try makeReplacementHarness()
        let entry = seedLibraryEntry("IMG_1615.HEIC")
        let id = entry.source.identifier
        resolver.setSecondaries(["IMG_1615.HEIC-original", "Adjustments.plist"], for: id)
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: id)
        resolver.setEditRevision(.unavailable, for: id)
        resolver.set(.failure(photoKitFailure(.missingResource, for: "IMG_1615.HEIC"), times: 10), for: id)

        try await assertKeepsTheEndOfAMissingPhoto(entry, runner: omittingRunner(harness), harness: harness)

        XCTAssertEqual(
            resolver.editRecipeOmissionRequests(for: id),
            [.whenMissingOnDevice, .whenMissingOnDevice, .whenMissingOnDevice, .whenReportedMissing],
            "the render is the primary: its failure keeps the row's checks and its end")
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testARowAtItsThirdCheckRunsItsLastCheckNowAfterTheRecipePassAndBacksUpWithoutItsRecipe() async throws {
        let harness = try makeReplacementHarness()
        let entry = seedLibraryEntry("IMG_1615.HEIC")
        let id = entry.source.identifier
        resolver.setSecondaries(["IMG_1615.HEIC-original", "Adjustments.plist"], for: id)
        // Also a recipe that only the read from iCloud reports missing backs up on the last check.
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: id, onDevice: false)
        resolver.setEditRevision(.unavailable, for: id)
        // A row at its third check of three, waiting for a planned last check hours away.
        let planned = clock.now.addingTimeInterval(4 * 3600)
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0,
                lastError: BackupIssueRecord(
                    kind: .unknown, detail: BackupItemOutcome.sourceReportedMissingDetail, nextAttemptAt: planned,
                    automaticRetryAttempt: BackupSyncRunner.reportedMissingRechecks
                ).persistedValue, updatedAt: planned))
        let runner = omittingRunner(harness)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(resolver.resolveCount(for: id), 0, "a future planned check keeps the row waiting")
        XCTAssertTrue(uploader.requests.isEmpty)

        XCTAssertEqual(queueStore.reopenPhotosThatPhotosReportedMissingOnce(at: clock.now), 1)
        let swept = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(swept.state, .discovered)
        XCTAssertEqual(
            BackupIssueRecord.decode(swept.lastError),
            BackupIssueRecord(
                kind: .unknown, detail: BackupItemOutcome.sourceReportedMissingDetail,
                automaticRetryAttempt: BackupSyncRunner.reportedMissingRechecks),
            "the row keeps its used checks and owes no wait")
        XCTAssertEqual(swept.updatedAt, clock.now, "the swept row is due now")

        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(
            resolver.editRecipeOmissionRequests(for: id), [.whenReportedMissing],
            "the row's last check runs now and leaves the recipe out")
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_1615.HEIC", "IMG_1615.HEIC-original"])
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testAPendingReplacementOfAnEditedPhotoWithoutItsRecipeKeepsTodaysEnd() async throws {
        let harness = try makeReplacementHarness()
        let entry = seedLibraryEntry("IMG_1607.HEIC")
        let id = entry.source.identifier
        // An earlier photo still waits for its replacement, so this edit would replace an earlier upload.
        try harness.journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "waiting-old"), for: entry.source)
        hasher.contentSeeds[id] = "other"
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 9)), for: id)
        resolver.setSecondaries(["Adjustments.plist"], for: id)
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: id)

        try await assertKeepsTheEndOfAMissingPhoto(entry, runner: omittingRunner(harness), harness: harness)
        XCTAssertEqual(
            resolver.editRecipeOmissionRequests(for: id),
            [.whenMissingOnDevice, .whenMissingOnDevice, .whenMissingOnDevice, .whenReportedMissing],
            "the first check already resolves without the recipe, and the replacing guard still parks the row")
    }

    /// This device uploads an edited photo while Photos still serves its recipe. Then Photos renders the photo again:
    /// other bytes and the same recipe, which Photos now reports missing on the device. The manifest proves the earlier
    /// upload with other bytes; the journal names nothing yet.
    private func uploadThenRenderAgainWithoutTheRecipe(
        _ harness: ReplacementHarness
    ) async throws -> UploadBackupSyncQueueEntry {
        let first = seedLibraryEntry("IMG_1615.HEIC")
        let id = first.source.identifier
        resolver.setEditRevision(.unavailable, for: id)
        resolver.setSecondaries(["IMG_1615.HEIC-original", "Adjustments.plist"], for: id)
        resolver.setSecondaryResource(.photoKit(role: "originalPhoto", ordinal: 0), forName: "IMG_1615.HEIC-original")
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()
        XCTAssertEqual(state(of: first), .completed)
        XCTAssertEqual(
            uploader.requests.map(\.name), ["IMG_1615.HEIC", "IMG_1615.HEIC-original", "Adjustments.plist"])
        hasher.contentSeeds[id] = "rendered-again"
        harness.remote.active = [testUID("IMG_1615.HEIC")]
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: id)
        let renderedAgain = resolver.defaultModified.addingTimeInterval(60)
        resolver.setModified(renderedAgain, for: id)
        let edited = seedLibraryEntry(
            "IMG_1615.HEIC",
            revisionOffset: UploadBackupRevision(date: renderedAgain).rawValue
                - UploadBackupRevision(date: resolver.defaultModified).rawValue)
        XCTAssertFalse(harness.replacement.isReplacing(edited.source), "only the duplicate check names the upload")
        return edited
    }

    /// Runs the first check, expects it to wait, then the three later checks, and expects the end of a missing photo.
    /// Nothing uploads after the earlier upload and nothing moves to the trash.
    private func assertTheEarlierUploadWithItsRecipeStays(
        _ edited: UploadBackupSyncQueueEntry, harness: ReplacementHarness,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let id = edited.source.identifier
        let runner = omittingRunner(harness)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(uploader.requests.count, 3, "the first check uploads nothing", file: file, line: line)
        XCTAssertTrue(
            harness.remote.trashCalls.isEmpty, "the first check moves nothing to the trash", file: file, line: line)
        let waiting = try XCTUnwrap(
            queueStore.entry(for: edited.source, revision: edited.revision), file: file, line: line)
        XCTAssertEqual(waiting.state, .discovered, "the row waits for its next check", file: file, line: line)
        let issue = try XCTUnwrap(BackupIssueRecord.decode(waiting.lastError), file: file, line: line)
        XCTAssertEqual(issue.detail, BackupItemOutcome.sourceReportedMissingDetail, file: file, line: line)
        XCTAssertEqual(issue.automaticRetryAttempt, 1, file: file, line: line)
        clock.advance(by: 3600)
        for wait in [7200.0, 14_400] {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            clock.advance(by: wait)
        }
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(
            Array(resolver.editRecipeOmissionRequests(for: id).suffix(4)),
            [.whenMissingOnDevice, .whenMissingOnDevice, .whenMissingOnDevice, .whenReportedMissing],
            "every check resolves without the recipe, and the backup keeps the earlier upload", file: file, line: line)
        XCTAssertEqual(uploader.requests.count, 3, "nothing uploads", file: file, line: line)
        XCTAssertTrue(
            harness.remote.trashCalls.isEmpty, "the earlier upload with its recipe stays", file: file, line: line)
        let row = try XCTUnwrap(queueStore.entry(for: edited.source, revision: edited.revision), file: file, line: line)
        XCTAssertEqual(
            row.state, .sourceMissing, "after its three checks the row ends as a missing photo, as before",
            file: file, line: line)
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError), missingPairedVideoRecord, file: file, line: line)
        XCTAssertEqual(progress.needsAttention, 1, file: file, line: line)
    }

    func testAnEditWhoseDuplicateCheckFindsTheEarlierUploadWithItsRecipeNeverReplacesIt() async throws {
        let harness = try makeReplacementHarness()
        let edited = try await uploadThenRenderAgainWithoutTheRecipe(harness)

        try await assertTheEarlierUploadWithItsRecipeStays(edited, harness: harness)
    }

    /// Proton already holds the new render, for example from another device: the duplicate check skips the upload
    /// and would settle the photo against that copy, which replaces this device's earlier upload.
    func testAnEditThatProtonAlreadyHoldsNeverReplacesTheEarlierUploadWithItsRecipe() async throws {
        let harness = try makeReplacementHarness()
        let edited = try await uploadThenRenderAgainWithoutTheRecipe(harness)
        let contentHash = "ch(\(UploadContentSHA1.hexString(digest: FakeHasher.digest(ofSeed: "rendered-again"))))"
        checker.remoteItemsByNameHash["nh(IMG_1615.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1615.HEIC)", contentHash: contentHash, linkState: .active, linkID: "other-device")
        ]
        harness.remote.active.insert(PhotoUID(volumeID: "vol", nodeID: "other-device"))

        try await assertTheEarlierUploadWithItsRecipeStays(edited, harness: harness)
    }

    func testWithoutTheEditJournalAnEditedPhotoWithoutItsRecipeKeepsTodaysEnd() async throws {
        let entry = seedLibraryEntry("IMG_1607.HEIC")
        resolver.setSecondaries(["Adjustments.plist"], for: entry.source.identifier)
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: entry.source.identifier)
        resolver.setEditRevision(.unavailable, for: entry.source.identifier)

        // The journal file could not be read, so the backup cannot tell which earlier uploads an edit replaces.
        try await assertKeepsTheEndOfAMissingPhoto(
            entry, runner: makeRunner(editReplacement: nil, leavesOutMissingEditRecipes: true),
            omissionAllowed: false)
        XCTAssertEqual(
            resolver.editRecipeOmissionRequests(for: entry.source.identifier),
            [.whenMissingOnDevice, .whenMissingOnDevice, .whenMissingOnDevice, .whenReportedMissing],
            "every check resolves without the recipe, and the runner still parks the unprovable replacement")
    }

    func testAnAlbumBackupNeverLeavesAMissingRecipeOut() async throws {
        let entry = seedLibraryEntry("IMG_1607.HEIC")
        resolver.setSecondaries(["Adjustments.plist"], for: entry.source.identifier)
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: entry.source.identifier)
        let harness = try makeReplacementHarness()
        // An album backup uses the same resolver but keeps the setting off.
        let album = makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)

        try await assertKeepsTheEndOfAMissingPhoto(entry, runner: album, omissionAllowed: false, harness: harness)
    }

    func testADismissedPhotoIsNeverBackedUpWithoutItsRecipe() async throws {
        let entry = seedLibraryEntry("IMG_1607.HEIC")
        // The person dismissed the photo that Photos reported missing after its checks.
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0,
                lastError: missingPairedVideoRecord.persistedValue, updatedAt: clock.now.addingTimeInterval(-60)))
        XCTAssertEqual(
            try queueStore.entry(for: entry.source, revision: entry.revision)?.isDismissedSourceRecheck, true)
        resolver.setSecondaries(["Adjustments.plist"], for: entry.source.identifier)
        resolver.setAdjustmentRecipeReportedMissing("Adjustments.plist", for: entry.source.identifier)
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: entry.source.identifier)

        _ = await omittingRunner(try makeReplacementHarness()).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(resolver.omissionRequests(for: entry.source.identifier), [false])
        XCTAssertEqual(resolver.editRecipeOmissionRequests(for: entry.source.identifier), [.never])
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.state, .dismissedFailure)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testAnAlbumBackupNeverLeavesAMissingVideoOut() async throws {
        let entry = seedUneditedLivePhotoWithMissingVideo()
        let harness = try makeReplacementHarness()
        // An album backup uses the same resolver but keeps the setting off.
        let album = makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)

        try await assertKeepsTheEndOfAMissingPhoto(entry, runner: album, omissionAllowed: false, harness: harness)
    }

    func testADismissedMissingPhotoIsNeverBackedUpWithoutItsVideo() async throws {
        let entry = seedLibraryEntry("IMG_1.HEIC")
        // The person dismissed the photo that Photos reported missing after its checks.
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0,
                lastError: missingPairedVideoRecord.persistedValue, updatedAt: clock.now.addingTimeInterval(-60)))
        XCTAssertEqual(
            try queueStore.entry(for: entry.source, revision: entry.revision)?.isDismissedSourceRecheck, true)
        resolver.setSecondaries(["IMG_1.MOV"], for: entry.source.identifier)
        resolver.setPairedVideoReportedMissing("IMG_1.MOV", for: entry.source.identifier)
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: entry.source.identifier)

        _ = await omittingRunner(try makeReplacementHarness()).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(resolver.omissionRequests(for: entry.source.identifier), [false])
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.state, .dismissedFailure)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testAStoppedPlainPhotoUploadKeepsItsChecksAndLeavesTheVideoOutAgain() async throws {
        let entry = seedUneditedLivePhotoWithMissingVideo()
        let harness = try makeReplacementHarness()
        try await runReportedMissingChecks(omittingRunner(harness), for: entry)
        let checked = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision)).lastError
        let running = RunningUntilCancelledUploader()
        let stopped = omittingRunner(harness, uploader: running)

        let drain = Task {
            let progress = await stopped.runUntilDrained(mode: .eligibleOnly)
            // A pass that starts no upload ends the wait below as well.
            await running.started.signal()
            return progress
        }
        await running.started.wait()
        guard !running.requests.isEmpty else {
            XCTFail("the last check uploads the still")
            _ = await drain.value
            return
        }
        let uploading = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(uploading.state, .uploading)
        XCTAssertNil(uploading.lastError, "the omission stays in memory, like every upload's state")
        await stopped.stop()
        _ = await drain.value

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .queuedForUpload)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertEqual(row.lastError, checked, "the queue keeps the checks unchanged and stores no omission")
        XCTAssertEqual(running.requests.map(\.tags), [[]])
        _ = await omittingRunner(harness).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(resolver.omissionRequests(for: entry.source.identifier), [false, false, false, true, true])
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic"])
        XCTAssertEqual(uploader.requests.first?.tags, [])
    }

    func testANetworkFailureOfThePlainPhotoUploadStartsTheChecksAgain() async throws {
        let entry = seedUneditedLivePhotoWithMissingVideo()
        let failing = MockUploader(
            workDuration: .milliseconds(1), deliverProgress: false, networkFailures: ["live.heic": 1])
        let runner = omittingRunner(try makeReplacementHarness(), uploader: failing)
        try await runReportedMissingChecks(runner, for: entry)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        clock.advance(by: 600)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .discovered)
        let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
        XCTAssertEqual(
            issue.detail, BackupItemOutcome.sourceReportedMissingDetail, "a different failure starts the checks again")
        XCTAssertEqual(issue.automaticRetryAttempt, 1)
        XCTAssertEqual(
            Array(resolver.omissionRequests(for: entry.source.identifier).prefix(5)),
            [false, false, false, true, false])
        XCTAssertEqual(failing.requests.map(\.name), ["live.heic"])
        XCTAssertEqual(failing.requests.first?.tags, [])
    }

    func testAResolverWithoutLivePhotoVideosNeverLeavesAnythingOut() async throws {
        let entry = seedEntry("live.heic")
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        let plain = DefaultOnlyResolver(inner: resolver)

        let resolved = try await plain.resolve(
            entry, onPreparationProgress: { _ in }, readAdmission: { _ in }, omittingMissingPairedVideo: true,
            omittingMissingEditRecipe: .whenReportedMissing)

        XCTAssertEqual(resolved?.omitsMissingPairedVideo, false)
        XCTAssertEqual(resolved?.secondaries.map(\.descriptor.filename), ["live.mov"])
        XCTAssertEqual(
            resolver.omissionRequests(for: entry.source.identifier), [], "the default resolves the whole entry")
    }

    // MARK: - The first index build and the timeline order pass

    /// A runner whose resolver logs every call, and the number of reports of a pass without an index build. The runner
    /// itself never reports; it tells the controller whether any upload work is left.
    private func signalRunner(
        throttleInputs: BackupThrottleInputs = .unconstrained, queue: (any UploadBackupSyncQueueStore)? = nil
    ) -> (BackupSyncRunner, () -> Int) {
        let log = BackupEventLog()
        let resolver = SpyIdentityResolver(inner: makePipeline(), log: log)
        let runner = makeRunner(identityResolver: resolver, queue: queue, throttleInputs: { throttleInputs })
        return (runner, { log.events.filter { $0 == "manifest.remoteIndexPreparationNotNeeded" }.count })
    }

    func testB1UnknownRunnerSummariesPreservePublishedCounts() async throws {
        let entry = seedEntry("unknown-summary.jpg")
        let inner = try XCTUnwrap(queueStore)
        let queue = SpyQueueStore(inner: inner, log: BackupEventLog())
        let runner = makeRunner(queue: queue)
        let recorder = BackupProgressRecorder()
        await runner.setOnProgress { recorder.append($0) }
        let previous = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(previous.total, 1)
        let publishedBeforeFaults = recorder.snapshots.count
        for occurrence in [1, 2] {
            let fault = try SQLiteReadInterrupt(
                in: inner, matching: "SELECT state, source_kind", occurrence: occurrence)
            let result = await runner.runUntilDrained()
            fault.stop()
            XCTAssertTrue(fault.fired, "summary occurrence \(occurrence)")
            XCTAssertTrue(queue.isOperational())
            XCTAssertEqual(result.total, previous.total, "Unknown summary must retain counts: \(occurrence)")
            XCTAssertEqual(result.uploaded, previous.uploaded, "Unknown summary must retain completion: \(occurrence)")
        }
        XCTAssertFalse(
            recorder.snapshots.dropFirst(publishedBeforeFaults).contains { $0.total == 0 },
            "An unknown initial summary must not publish empty progress")
        let fault = try SQLiteReadInterrupt(in: inner, matching: "SELECT state, source_kind")
        _ = await runner.removeSources(kind: entry.source.kind, identifiers: [entry.source.identifier])
        fault.stop()
        let afterRemoval = await runner.currentProgress()
        XCTAssertTrue(fault.fired)
        XCTAssertEqual(afterRemoval.total, previous.total, "Unknown refresh must retain the last count")
        XCTAssertNil(try inner.entry(for: entry.source, revision: entry.revision))
    }

    func testB1UnknownErrorStateDoesNotRevertOrRetryTheRow() async throws {
        let row = seedEntry("unknown-error-state.jpg", ageSeconds: 120)
        let next = seedEntry("after-unknown-error.jpg")
        let inner = try XCTUnwrap(queueStore)
        let events = BackupEventLog()
        let queue = SpyQueueStore(inner: inner, log: events, unknownEntryReads: 1)
        let identity = TransportCancellingStageResolver(
            inner: makePipeline(), stage: "primary", failure: UploadError.backend("read failed"),
            cancelledName: row.originalFilename)
        _ = await makeRunner(
            identityResolver: identity, queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1)
        )
        .runUntilDrained(mode: .eligibleOnly)
        let kept = try XCTUnwrap(inner.entry(for: row.source, revision: row.revision))
        XCTAssertEqual(queue.failedEntryReads, 1)
        XCTAssertEqual(resolver.resolveCount(for: next.source.identifier), 0)
        XCTAssertEqual(kept.state, .checking, "Unknown current state must not authorize a retry")
        XCTAssertEqual(kept.attempts, row.attempts)
        XCTAssertEqual(kept.lastError, row.lastError)
        XCTAssertFalse(events.events.contains("queue.state:discovered"))
    }

    func testB1UnknownReceiptPresenceStopsBeforeCancellationReversion() async throws {
        let row = seedEntry("unknown-receipt.jpg")
        let inner = try XCTUnwrap(queueStore)
        let queue = SpyQueueStore(inner: inner, log: BackupEventLog(), unknownEntryReads: 1)
        queue.beforeReconciliationMark = { _ in false }
        let runner = makeRunner(queue: queue)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        do { try await runner.checkCancellation() } catch {
            XCTFail("Unknown presence must not become a removal cancellation: \(error)")
        }
        let kept = try XCTUnwrap(inner.entry(for: row.source, revision: row.revision))
        XCTAssertEqual(queue.failedEntryReads, 1)
        XCTAssertEqual(kept.state, .uploading, "Unknown presence is not proof that the row was removed")
        XCTAssertEqual(kept.attempts, row.attempts)
        XCTAssertEqual(kept.lastError, row.lastError)
    }

    /// The receipt write was refused and the row cannot be read to tell a removed row from a failed write: the pass
    /// stops as a store failure. The photo is not cancelled as if it were removed (#1153).
    func testAnUnreadableRowAfterARefusedReceiptWriteIsAStoreFailureNotARemoval() async throws {
        let row = seedEntry("unknown-after-refused.jpg")
        let inner = try XCTUnwrap(queueStore)
        let queue = SpyQueueStore(inner: inner, log: BackupEventLog())
        queue.beforeReconciliationMark = { _ in false }
        queue.unknownReadAfterRefusedMark = true
        let runner = makeRunner(queue: queue)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        do { try await runner.checkCancellation() } catch {
            XCTFail("An unreadable row must not become a removal cancellation: \(error)")
        }
        XCTAssertEqual(queue.failedEntryReads, 1)
        let kept = try XCTUnwrap(inner.entry(for: row.source, revision: row.revision))
        XCTAssertEqual(kept.state, .uploading, "an unreadable row is no proof of a removal")
        XCTAssertEqual(kept.attempts, row.attempts)
    }

    func testB1UnknownDeferredStateDoesNotRevertTheRow() async throws {
        let row = seedEntry("unknown-deferred.jpg")
        let inner = try XCTUnwrap(queueStore)
        resolver.setDeferredMaterialization(for: row.source.identifier, mismatchOnce: true)
        let queue = SpyQueueStore(inner: inner, log: BackupEventLog(), unknownEntryReads: 1)
        _ = await makeRunner(queue: queue).runUntilDrained(mode: .eligibleOnly)
        let kept = try XCTUnwrap(inner.entry(for: row.source, revision: row.revision))
        XCTAssertEqual(queue.failedEntryReads, 1)
        XCTAssertEqual(kept.state, .checking, "Unknown state cannot authorize policy reversion")
        XCTAssertEqual(kept.attempts, row.attempts)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testB1UnknownSecondaryStateRetainsTheReceiptAndPendingPreflight() async throws {
        let row = seedEntry("unknown-secondary.jpg", ageSeconds: 120)
        let next = seedEntry("after-unknown-secondary.jpg")
        let inner = try XCTUnwrap(queueStore)
        resolver.setSecondaries(["paired.mov"], for: row.source.identifier)
        let queue = SpyQueueStore(inner: inner, log: BackupEventLog(), unknownEntryReads: 1)
        _ = await makeRunner(queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1)).runUntilDrained(
            mode: .eligibleOnly)
        let kept = try XCTUnwrap(inner.entry(for: row.source, revision: row.revision))
        XCTAssertEqual(queue.failedEntryReads, 1)
        XCTAssertEqual(
            resolver.resolveCount(for: next.source.identifier), 0,
            "Unknown secondary state must stop further source admission")
        XCTAssertEqual(kept.state, .needsRemoteReconciliation, "Unknown settlement state must retain the receipt")
        XCTAssertNotNil(kept.remoteCommitReconciliation)
        XCTAssertNotEqual(stateStore.record(for: row.source, revision: row.revision)?.isComplete, true)
    }

    func testB1UnknownSecondaryReceiptPresenceDoesNotRevertTheRow() async throws {
        let row = seedEntry("unknown-secondary-receipt.jpg", ageSeconds: 120)
        let next = seedEntry("after-unknown-secondary-receipt.jpg")
        let inner = try XCTUnwrap(queueStore)
        resolver.setSecondaries(["paired.mov"], for: row.source.identifier)
        let queue = SpyQueueStore(inner: inner, log: BackupEventLog(), unknownEntryReads: 1)
        queue.beforeReconciliationMark = { $0.source == row.source }
        _ = await makeRunner(queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1)).runUntilDrained(
            mode: .eligibleOnly)
        let kept = try XCTUnwrap(inner.entry(for: row.source, revision: row.revision))
        XCTAssertEqual(queue.failedEntryReads, 1)
        XCTAssertEqual(
            resolver.resolveCount(for: next.source.identifier), 0,
            "Unknown secondary state must stop further source admission")
        XCTAssertEqual(kept.state, .uploading, "Unknown secondary presence cannot authorize reversion")
        XCTAssertNotEqual(stateStore.record(for: row.source, revision: row.revision)?.isComplete, true)
    }

    func testB1UnknownDiscardReadStopsBeforeAnotherSourceStarts() async throws {
        let row = seedEntry("missing-unknown.jpg", ageSeconds: 120)
        let next = seedEntry("after-missing.jpg")
        resolver.set(.missing, for: row.source.identifier)
        let queue = SpyQueueStore(inner: queueStore, log: BackupEventLog(), unknownEntryReads: 1)
        queue.refusesMissingRemoval = true
        _ = await makeRunner(queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1))
            .runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(queue.failedEntryReads, 1)
        XCTAssertEqual(
            resolver.resolveCount(for: next.source.identifier), 0,
            "An unknown discard read must stop the pass before another source starts")
        XCTAssertNotNil(try queueStore.entry(for: row.source, revision: row.revision))
    }

    func testB1UnknownDraftPresenceCannotCertifyNoUploadWork() async throws {
        let inner = try XCTUnwrap(queueStore)
        let queue = SpyQueueStore(inner: inner, log: BackupEventLog())
        let fault = try SQLiteReadInterrupt(in: inner, matching: "SELECT 1 FROM backup_sync_queue WHERE state IN")
        defer { fault.stop() }
        let result = await makeRunner(queue: queue).runUntilDrained(mode: .eligibleOnly)
        XCTAssertTrue(fault.fired)
        XCTAssertTrue(queue.isOperational())
        XCTAssertFalse(result.leavesNoUploadWork, "An unknown draft read cannot certify a completed queue")
    }

    func testB1AnUnknownDraftReadOnAnOperationalQueueCannotCertifyNoUploadWork() async throws {
        // The spy answers the draft read unknown without touching the store, so the health guards of
        // `isQueueOperational()` cannot mask the typed read: the unknown alone must refuse the claim.
        let inner = try XCTUnwrap(queueStore)
        let queue = SpyQueueStore(inner: inner, log: BackupEventLog(), unknownContainsAnyReads: 1)
        let result = await makeRunner(queue: queue).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(queue.failedContainsAnyReads, 1)
        XCTAssertTrue(queue.isOperational())
        XCTAssertFalse(result.leavesNoUploadWork, "an unknown draft read cannot certify no upload work")
    }

    func testAPassWithNothingQueuedLeavesNoUploadWork() async {
        let (runner, signals) = signalRunner()
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertTrue(progress.leavesNoUploadWork, "a backed-up library needs no index build")
        XCTAssertEqual(signals(), 0, "the controller reports once it knows that the scan finished")
    }

    func testAPassThatWaitsForWiFiLeavesUploadWork() async {
        _ = seedEntry("waiting.jpg")
        let (runner, _) = signalRunner(
            throttleInputs: BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: false))
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertTrue(progress.isWaitingForWiFi)
        XCTAssertFalse(progress.leavesNoUploadWork, "the index build can start as soon as Wi-Fi comes")
    }

    func testAPassWhoseNextPhotoIsDueLaterLeavesUploadWork() async {
        let entry = seedEntry("later.jpg")
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0, lastError: nil,
                updatedAt: clock.now.addingTimeInterval(3_600)))
        let (runner, _) = signalRunner()
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertFalse(progress.leavesNoUploadWork, "the index build can start when the photo is due")
    }

    func testAPassThatPreparesTheIndexLeavesNoClaimOfNoUploadWork() async {
        let entry = seedEntry("ready.jpg")
        let (runner, _) = signalRunner()
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertFalse(progress.leavesNoUploadWork, "this pass prepared the index")
    }

    func testAParkedDraftWithALaterRecheckLeavesUploadWork() async {
        let issue = BackupIssueRecord(
            kind: .remoteService, detail: "draft", nextAttemptAt: clock.now.addingTimeInterval(3_600))
        let entry = seedEntry("draft.jpg", state: .blockedByDraft)
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .blockedByDraft, attempts: 0,
                lastError: issue.persistedValue, updatedAt: clock.now.addingTimeInterval(3_600)))
        let (runner, _) = signalRunner()
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .blockedByDraft, "the re-check is not due yet")
        XCTAssertFalse(progress.leavesNoUploadWork, "the re-check of the draft can start an index build")
    }

    func testAFailedQueueReadLeavesNoClaimOfNoUploadWork() async {
        let queue = SpyQueueStore(inner: queueStore, log: BackupEventLog(), failsRunnableDateRead: true)
        let (runner, _) = signalRunner(queue: queue)
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertFalse(progress.leavesNoUploadWork, "an unreadable queue proves nothing")
    }

    func testAFileThatPhotosCannotFindForAListedPhotoIsCheckedAgainLater() async throws {
        // The photo is still listed; only its file cannot be found. It waits for the checks of a missing file
        // instead of leaving the backup, so catalog recovery does not add it back on every pass.
        let entry = seedEntry("unknown.heic")
        resolver.set(
            .failure(photoKitFailure(.identifierNotFound, for: "unknown.heic"), times: 1), for: entry.source.identifier)

        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .discovered)
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.detail, BackupItemOutcome.sourceReportedMissingDetail)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 1)
    }

    func testPhotoTheCameraStillProcessesWaitsForTheEndOfItsWindowWithoutPolling() async throws {
        let entry = seedEntry("processing.heic")
        let windowEnd = clock.now.addingTimeInterval(600)
        resolver.set(.notReady(times: 1, until: windowEnd), for: entry.source.identifier)

        // The library pass waits for nothing: the photo stays due at the end of the camera window.
        let runner = makeRunner()
        let parked = await runner.runUntilDrained(mode: .eligibleOnly)
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .discovered, "a state that older builds know, never a failure")
        XCTAssertEqual(row.attempts, 0)
        let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
        XCTAssertEqual(issue.kind, .unknown)
        XCTAssertEqual(issue.detail, "error.upload_source_not_ready")
        XCTAssertEqual(issue.nextAttemptAt, windowEnd)
        XCTAssertEqual(BackupFailedItem(entry: row).category, .automatic)
        XCTAssertEqual(row.updatedAt.timeIntervalSince1970, windowEnd.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(parked.failed, 0)
        XCTAssertTrue(clock.sleeps.isEmpty)
        XCTAssertTrue(uploader.requests.isEmpty)

        // A pass before that date does not look at the photo again.
        clock.advance(by: 300)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 1)

        // One check at the end of the window backs up whatever version exists.
        clock.advance(by: 301)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.count, 1)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 2)
    }

    func testAnAlbumBackupTheUserWaitsForChecksAWaitingPhotoEvery30Seconds() async throws {
        let entry = seedEntry("processing-wait.heic")
        resolver.set(.notReady(times: 2, until: clock.now.addingTimeInterval(600)), for: entry.source.identifier)

        // A one-shot drain must not sleep through the camera's whole window once the finished photo exists.
        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(clock.sleeps.count, 2)
        XCTAssertEqual(try XCTUnwrap(clock.sleeps.first), 30, accuracy: 0.001)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 3)
    }

    func testAPhotoThatDoesNotFitIntoTheAccountWaitsWithoutACopyOrAnAttempt() async throws {
        let entry = seedEntry("huge.mov")
        resolver.setDeferredMaterialization(for: entry.source.identifier)
        uploader.remoteCapacityBytes = 0

        let progress = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .discovered, "a full account is not the photo's fault")
        XCTAssertEqual(row.attempts, 0)
        let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
        XCTAssertEqual(issue.kind, .accountStorage)
        XCTAssertEqual(
            row.updatedAt.timeIntervalSince(clock.now), BackupSyncRunner.accountStorageRecheckInterval, accuracy: 1)
        XCTAssertEqual(resolver.materializeCount(for: entry.source.identifier), 0, "no copy of a file that cannot fit")
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(progress.failed, 0)

        // More storage, then Back Up Now.
        uploader.remoteCapacityBytes = nil
        queueStore.makeRetryableWorkEligible(updatedAt: clock.now)
        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testReplacingOwnDraftLeavesTheStorageDecisionToProton() async throws {
        // The draft's own blocks may be what fills the account.
        let entry = seedEntry("full-draft.jpg")
        let hashes = expectedHashes(id: "full-draft.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash,
                contentHash: hashes.contentHash,
                linkState: .draft,
                linkID: "full-draft",
                clientUID: "this-installation"
            )
        ]
        let pipeline = UploadDedupePipeline(
            store: identityStore,
            hasher: hasher,
            checker: checker,
            currentClientUID: "this-installation",
            now: { [clock] in clock!.now }
        )
        uploader.remoteCapacityBytes = 0

        _ = await makeRunner(identityResolver: pipeline).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertTrue(try XCTUnwrap(uploader.requests.first).overrideExistingDraft)
    }

    func testAnAlbumBackupTheUserWaitsForEndsWhenTheAccountIsFull() async throws {
        let entry = seedEntry("full-account.mov")
        uploader.remoteCapacityBytes = 0

        let progress = await makeRunner().runUntilDrained()

        XCTAssertFalse(progress.isRunning)
        XCTAssertTrue(clock.sleeps.isEmpty, "the drain must not sleep until the next storage check")
        XCTAssertEqual(state(of: entry), .discovered)
        XCTAssertEqual(progress.failed, 0)
    }

    func testALivePhotoVideoThatDoesNotFitIntoTheAccountWaitsWithoutAnAttempt() async throws {
        let entry = seedEntry("fits.heic")
        resolver.setSecondaries(["too-large.mov"], for: entry.source.identifier)
        // The photo (1 byte) fits, its paired video (2 bytes) does not.
        uploader.remoteCapacityBytes = 1

        let progress = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertFalse(row.state.isTerminalSuccess)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertEqual(try XCTUnwrap(BackupIssueRecord.decode(row.lastError)).kind, .accountStorage)
        XCTAssertFalse(uploader.requests.contains { $0.name == "too-large.mov" })
        XCTAssertEqual(progress.failed, 0)

        uploader.remoteCapacityBytes = nil
        queueStore.makeRetryableWorkEligible(updatedAt: clock.now)
        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry)?.isTerminalSuccess, true)
        XCTAssertEqual(uploader.requests.filter { $0.name == "fits.heic" }.count, 1, "the photo uploads only once")
    }

    func testALargeVideoWithoutSpaceOnTheDeviceWaitsForSpace() async throws {
        let entry = seedEntry("prores.mov")
        resolver.setDeferredMaterialization(for: entry.source.identifier)
        resolver.set(.needsFreeSpaceOnCopy(times: 1), for: entry.source.identifier)

        let progress = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .discovered)
        XCTAssertEqual(row.attempts, 0, "missing space on the device is not the photo's fault")
        let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
        XCTAssertEqual(issue.kind, .deviceStorage)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(resolver.materializeCount(for: entry.source.identifier), 1)
        XCTAssertTrue(uploader.requests.isEmpty)

        queueStore.makeRetryableWorkEligible(updatedAt: clock.now)
        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testBackUpNowChecksAWaitingPhotoAgain() async throws {
        let entry = seedEntry("waiting.heic")
        resolver.set(.notReady(times: 1, until: clock.now.addingTimeInterval(600)), for: entry.source.identifier)
        let runner = makeRunner()
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 1)

        // The camera finished without a change notification reaching the app; Back Up Now finds it done.
        queueStore.makeRetryableWorkEligible(updatedAt: clock.now)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 2)
    }

    func testTwoRevisionsOfOnePhotoNeverRunAtTheSameTime() async throws {
        // The camera's preliminary version and the finished photo can both be due in one wave.
        let preliminary = seedEntry("same.heic")
        let finished = seedEntry("same.heic", revisionOffset: 1_000_000)
        resolver.setSlowResolve(for: preliminary.source.identifier)

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(resolver.peakConcurrentResolves(for: preliminary.source.identifier), 1)
        XCTAssertEqual(resolver.resolveCount(for: preliminary.source.identifier), 2)
        XCTAssertEqual(uploader.requests.count, 1, "the second revision finds the photo backed up")
        XCTAssertEqual(progress.failed, 0)
        XCTAssertNotEqual(state(of: finished), .failed)
    }

    func testPersistedRetryDelaySurvivesRunnerRecreation() async throws {
        let entry = seedEntry("resume-after-backoff.jpg", ageSeconds: -30)

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(try XCTUnwrap(clock.sleeps.first), 30, accuracy: 0.001)
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(uploader.requests.count, 1)
    }

    func testEligibleOnlyDrainLeavesFutureRetryAndProcessesNewDueWork() async throws {
        let delayed = seedEntry("delayed-retry.jpg", ageSeconds: -3_600)
        let runner = makeRunner()

        let idle = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertFalse(idle.isRunning)
        XCTAssertEqual(state(of: delayed), .discovered)
        XCTAssertTrue(clock.sleeps.isEmpty, "reconcile must not sleep behind a future retry date")
        XCTAssertTrue(uploader.requests.isEmpty)

        let newlyDiscovered = seedEntry("newly-discovered.jpg")
        let drained = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: newlyDiscovered), .completed)
        XCTAssertEqual(state(of: delayed), .discovered, "the delayed row keeps its eligibility date")
        XCTAssertEqual(uploader.requests.map(\.name), ["newly-discovered.jpg"])
        XCTAssertEqual(drained.uploaded, 1)
        XCTAssertFalse(drained.isRunning)
        XCTAssertTrue(clock.sleeps.isEmpty, "eligible-only reconciliation must return to observe new queue writes")
    }

    func testEligibleOnlyDrainReturnsImmediatelyWhenRuntimePolicyIsClosed() async throws {
        let due = seedEntry("offline.jpg")
        let runner = makeRunner(throttleInputs: {
            BackupThrottleInputs(isNetworkAvailable: false)
        })

        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertTrue(progress.isPausedByPolicy)
        XCTAssertFalse(progress.isRunning)
        XCTAssertEqual(state(of: due), .discovered)
        XCTAssertTrue(clock.sleeps.isEmpty, "the controller owns the next date-driven retry")
        XCTAssertEqual(resolver.resolveCount(for: due.source.identifier), 0)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testClaimedRetryCannotBeDroppedWhenScanMakesItDueAgain() async throws {
        let entry = seedEntry("raced-retry.jpg")
        resolver.set(.transientFailure(times: 1), for: entry.source.identifier)
        let queue = ReenqueueOnFirstRetryQueueStore(inner: queueStore, now: { [clock] in clock!.now })

        let progress = await makeRunner(queue: queue).runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 2)
        XCTAssertEqual(uploader.requests.map(\.name), ["raced-retry.jpg"])
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(progress.checking, 0, "every atomically claimed row must have a worker")
    }

    func testEligibleOnlyPreservesPolicyPauseFromSecondRuntimeSample() async throws {
        let due = seedEntry("network-changed.jpg")
        let inputs = BackupThrottleSequence([
            .unconstrained,
            BackupThrottleInputs(isNetworkAvailable: false),
        ])

        let progress = await makeRunner(throttleInputs: { inputs.next() })
            .runUntilDrained(mode: .eligibleOnly)

        XCTAssertTrue(progress.isPausedByPolicy)
        XCTAssertFalse(progress.isRunning)
        XCTAssertEqual(state(of: due), .discovered)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testMobileDataOffHoldsExpensiveNetworkWithoutSpendingRetryBudget() async throws {
        let due = seedEntry("cellular.jpg")
        let runner = makeRunner(throttleInputs: {
            BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: false)
        })

        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertTrue(progress.isPausedByPolicy)
        XCTAssertTrue(progress.isWaitingForWiFi)
        XCTAssertEqual(state(of: due), .discovered)
        XCTAssertEqual(try queueStore.entry(for: due.source, revision: due.revision)?.attempts, 0)
        XCTAssertEqual(resolver.resolveCount(for: due.source.identifier), 0)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(BackupStatus(progress: progress, isScanning: false).phase, .waitingForWiFi)
    }

    func testMobileDataOnKeepsBackingUpOnExpensiveNetwork() async throws {
        let due = seedEntry("cellular-allowed.jpg")
        let runner = makeRunner(throttleInputs: {
            BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: true)
        })

        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertFalse(progress.isPausedByPolicy)
        XCTAssertFalse(progress.isWaitingForWiFi)
        XCTAssertEqual(state(of: due), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["cellular-allowed.jpg"])
        XCTAssertNotEqual(BackupStatus(progress: progress, isScanning: false).phase, .waitingForWiFi)
    }

    func testRunningWaveFinishesThenNoNewUploadStartsOnExpensiveNetwork() async throws {
        let first = seedEntry("a-first.jpg")
        let second = seedEntry("b-second.jpg")
        let network = BackupNetworkBox(BackupThrottleInputs(usesMobileData: false))
        let leaving = NetworkChangingUploader(inner: uploader) {
            network.set(BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: false))
        }

        let progress = await makeRunner(
            uploader: leaving,
            throttle: BackupThrottlePolicy(baseConcurrency: 1),
            throttleInputs: { network.current }
        ).runUntilDrained(mode: .eligibleOnly)

        let states = [state(of: first), state(of: second)]
        XCTAssertEqual(states.filter { $0 == .completed }.count, 1, "the started upload finishes")
        XCTAssertEqual(states.filter { $0 == .discovered }.count, 1, "no new upload starts")
        XCTAssertEqual(uploader.requests.count, 1)
        XCTAssertTrue(progress.isWaitingForWiFi)
    }

    func testDrainResumesByItselfWhenWiFiReturns() async throws {
        let due = seedEntry("resume-on-wifi.jpg")
        let inputs = BackupThrottleSequence([
            BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: false),
            BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: false),
            .unconstrained,
        ])

        let progress = await makeRunner(throttleInputs: { inputs.next() }).runUntilDrained()

        XCTAssertEqual(state(of: due), .completed)
        XCTAssertFalse(clock.sleeps.isEmpty, "the pass waited instead of failing")
        XCTAssertFalse(progress.isPausedByPolicy)
        XCTAssertFalse(progress.isWaitingForWiFi)
    }

    /// The device leaves Wi-Fi after the pass claimed a new photo, for example while the photo is prepared. The
    /// claim saw Wi-Fi; the transfer must not start on cellular data.
    func testPhotoClaimedOnWiFiDoesNotUploadAfterTheDeviceLeavesWiFi() async throws {
        let due = seedEntry("left-wifi.jpg")
        let network = BackupNetworkBox(BackupThrottleInputs(usesMobileData: false))
        let preparing = SourceRemovedDuringResolveResolver(inner: resolver)
        preparing.onResolve = { _ in
            network.set(BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: false))
        }

        let progress = await makeRunner(resolver: preparing, throttleInputs: { network.current })
            .runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(preparing.cleanupCount, 1, "the photo was claimed and prepared")
        XCTAssertTrue(uploader.requests.isEmpty, "no backup bytes on cellular data")
        XCTAssertEqual(state(of: due), .discovered)
        XCTAssertEqual(try queueStore.entry(for: due.source, revision: due.revision)?.attempts, 0)
        XCTAssertTrue(progress.isPausedByPolicy)
        XCTAssertTrue(progress.isWaitingForWiFi)
        XCTAssertEqual(BackupStatus(progress: progress, isScanning: false).phase, .waitingForWiFi)
    }

    /// The Live Photo's photo uploaded on Wi-Fi; its video must not follow on cellular data.
    func testLivePhotoVideoWaitsForWiFiWhenTheDeviceLeavesWiFiAfterThePhoto() async throws {
        let entry = seedEntry("left-wifi-live.heic")
        resolver.setSecondaries(["left-wifi-live.mov"], for: entry.source.identifier)
        let network = BackupNetworkBox(BackupThrottleInputs(usesMobileData: false))
        let leaving = NetworkChangingUploader(inner: uploader) {
            network.set(BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: false))
        }

        let progress = await makeRunner(uploader: leaving, throttleInputs: { network.current })
            .runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(leaving.requests.map(\.name), ["left-wifi-live.heic"])
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertFalse(row.state.isTerminalSuccess)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertTrue(progress.isWaitingForWiFi)

        network.set(BackupThrottleInputs(usesMobileData: false))
        _ = await makeRunner(uploader: leaving, throttleInputs: { network.current }).runUntilDrained(
            mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry)?.isTerminalSuccess, true)
        XCTAssertEqual(
            leaving.requests.map(\.name), ["left-wifi-live.heic", "left-wifi-live.mov"],
            "on Wi-Fi only the missing video uploads")
        XCTAssertEqual(leaving.requests.map(\.allowsExpensiveNetwork), [false, false])
    }

    /// The system refuses the bytes once the device is on cellular data. Whatever error the transport reports, the
    /// photo waits for Wi-Fi: no attempt, no retry delay.
    func testTransferRefusedAfterTheDeviceLeftWiFiWaitsWithoutAnAttempt() async throws {
        let due = seedEntry("refused.jpg")
        let row = try await runTransferThatLosesWiFi(failure: UploadError.backend("upload failed"), entry: due)
        XCTAssertEqual(row.attempts, 0, "the photo is fine; the network is not allowed")
        XCTAssertNil(BackupIssueRecord.decode(row.lastError))
    }

    func testTransferRefusedForCellularDataResumesAsSoonAsWiFiReturns() async throws {
        let due = seedEntry("not-connected.jpg")
        let row = try await runTransferThatLosesWiFi(failure: URLError(.notConnectedToInternet), entry: due)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertNil(
            BackupIssueRecord.decode(row.lastError)?.nextAttemptAt, "no network retry delay after Wi-Fi returns")
        XCTAssertLessThanOrEqual(row.updatedAt, clock.now)
    }

    private func runTransferThatLosesWiFi(
        failure: any Error, entry: UploadBackupSyncQueueEntry
    ) async throws -> UploadBackupSyncQueueEntry {
        let network = BackupNetworkBox(BackupThrottleInputs(usesMobileData: false))
        let refusing = NetworkChangingUploader(inner: uploader, failure: failure) {
            network.set(BackupThrottleInputs(isNetworkExpensive: true, usesMobileData: false))
        }

        let progress = await makeRunner(uploader: refusing, throttleInputs: { network.current })
            .runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(refusing.requests.map(\.allowsExpensiveNetwork), [false])
        XCTAssertTrue(progress.isWaitingForWiFi)
        XCTAssertEqual(progress.failed, 0)
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .queuedForUpload, "runnable again, with its duplicate check done")
        return row
    }

    /// The process network state before its first path: on cellular data, a backup with mobile data off must wait.
    func testBackupWaitsForTheFirstNetworkPathWhileMobileDataIsOff() async throws {
        let due = seedEntry("before-first-path.jpg")
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: .undetermined))
        let inputs: @Sendable () -> BackupThrottleInputs = {
            BackupThrottleInputs(runtime: runtime.snapshot(), usesMobileData: false)
        }

        let waiting = await makeRunner(throttleInputs: inputs).runUntilDrained(mode: .eligibleOnly)

        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertTrue(waiting.isWaitingForWiFi)
        XCTAssertEqual(state(of: due), .discovered)

        runtime.update {
            $0.network = LibraryNetworkState(path: LibraryNetworkPath(isSatisfied: true, availableInterfaces: [.wifi]))
        }
        let resumed = await makeRunner(throttleInputs: inputs).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: due), .completed)
        XCTAssertFalse(resumed.isWaitingForWiFi)
    }

    /// The system does not always mark the new path expensive, for example a VPN over cellular data after Wi-Fi
    /// dropped. The pushed network change itself stops the transfer that runs.
    func testRunningTransferStopsWhenThePushedNetworkMakesTheBackupWaitForWiFi() async throws {
        let due = seedEntry("wifi-dropped-mid-transfer.jpg")
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(
                network: LibraryNetworkState(path: LibraryNetworkPath(isSatisfied: true, availableInterfaces: [.wifi])))
        )
        let running = RunningUntilCancelledUploader()
        let runner = makeRunner(
            uploader: running,
            throttleInputs: { BackupThrottleInputs(runtime: runtime.snapshot(), usesMobileData: false) },
            runtimeChanges: { runtime.updates() }
        )
        let finished = expectation(description: "the pass ends")
        let progressBox = BackupProgressBox()
        let pass = Task {
            progressBox.set(await runner.runUntilDrained(mode: .eligibleOnly))
            finished.fulfill()
        }
        await running.started.wait()

        runtime.update {
            $0.network = LibraryNetworkState(
                path: LibraryNetworkPath(
                    isSatisfied: true, usedInterfaces: [.other], availableInterfaces: [.other, .cellular]))
        }
        await fulfillment(of: [finished], timeout: 5)
        // Without the reaction the transfer would run on; end it so the failure reports instead of hanging.
        if progressBox.value == nil { await runner.stop() }
        await pass.value

        XCTAssertEqual(running.cancellations, 1, "the pushed change cancels the transfer")
        let row = try XCTUnwrap(queueStore.entry(for: due.source, revision: due.revision))
        XCTAssertEqual(row.state, .queuedForUpload)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertNil(BackupIssueRecord.decode(row.lastError))
        let progress = try XCTUnwrap(progressBox.value)
        XCTAssertTrue(progress.isPausedByPolicy)
        XCTAssertTrue(progress.isWaitingForWiFi)
        XCTAssertEqual(progress.failed, 0)
        try await runner.checkCancellation()
    }

    func testBackupUploadsLetTheSystemRefuseCellularDataOnlyWhileMobileDataIsOff() async throws {
        let wiFiOnly = seedEntry("wifi-only.jpg")
        _ = await makeRunner(throttleInputs: { BackupThrottleInputs(usesMobileData: false) }).runUntilDrained()
        XCTAssertEqual(state(of: wiFiOnly), .completed)

        let anyNetwork = seedEntry("any-network.jpg")
        _ = await makeRunner(throttleInputs: { BackupThrottleInputs(usesMobileData: true) }).runUntilDrained()
        XCTAssertEqual(state(of: anyNetwork), .completed)

        XCTAssertEqual(uploader.requests.map(\.name), ["wifi-only.jpg", "any-network.jpg"])
        XCTAssertEqual(uploader.requests.map(\.allowsExpensiveNetwork), [false, true])
    }

    func testEveryBackupUploadCarriesTheReservationOfItsNetworkKind() async throws {
        let wiFiOnly = seedEntry("reserved-wifi-only.jpg")
        _ = await makeRunner(throttleInputs: { BackupThrottleInputs(usesMobileData: false) }).runUntilDrained()
        let anyNetwork = seedEntry("reserved-any-network.jpg")
        _ = await makeRunner(throttleInputs: { BackupThrottleInputs(usesMobileData: true) }).runUntilDrained()

        XCTAssertEqual(state(of: wiFiOnly), .completed)
        XCTAssertEqual(state(of: anyNetwork), .completed)
        XCTAssertEqual(uploader.requests.count, 2)
        XCTAssertEqual(uploader.uploadsWithoutTheirReservation, [], "every upload starts with its reservation")
        XCTAssertFalse(
            uploader.requests.contains { $0.networkReservation?.isActive == true },
            "the runner releases every reservation")
    }

    func testABackupUploadWaitsForAnUploadThatThePersonStartedWithoutAStallOrATry() async throws {
        let entry = seedEntry("waits-for-the-person.jpg")
        let person = try await uploader.admission.reserve(allowsExpensiveNetwork: true)
        let runner = makeRunner(
            uploadStallTimeout: 0.1, uploadStallPollInterval: 0.02,
            throttleInputs: { BackupThrottleInputs(usesMobileData: false) })
        let pass = Task { await runner.runUntilDrained() }
        try await waitUntilWaiting(uploader.admission)
        // Much longer than the stall timeout: the wait for the network is no stalled transfer.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(uploader.requests.count, 0, "no byte goes out beside the person's upload")

        person.release()
        await endWithin(pass, runner: runner)

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["waits-for-the-person.jpg"])
        XCTAssertEqual(uploader.reserveCalls, 1, "the wait is no stalled transfer: the stall watchdog ended no attempt")
        XCTAssertEqual(uploader.uploadsWithoutTheirReservation, [])
    }

    func testStopEndsAWaitForTheNetworkWithoutAnUpload() async throws {
        let entry = seedEntry("stopped-while-waiting.jpg")
        let person = try await uploader.admission.reserve(allowsExpensiveNetwork: true)
        defer { person.release() }
        let runner = makeRunner(throttleInputs: { BackupThrottleInputs(usesMobileData: false) })
        let pass = Task { await runner.runUntilDrained() }
        try await waitUntilWaiting(uploader.admission)

        await runner.stop()
        let ended = await endsWithin(pass)
        person.release()
        _ = await pass.value

        XCTAssertTrue(ended, "the stop ended the wait at once")
        XCTAssertEqual(uploader.requests.count, 0)
        XCTAssertEqual(uploader.admission.waitingCount, 0, "the wait ended")
        XCTAssertNotEqual(state(of: entry), .completed)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0, "no try is used")
    }

    func testAnExpiringWindowEndsAWaitForTheNetworkWithoutAnUpload() async throws {
        let entry = seedEntry("expired-while-waiting.jpg")
        let person = try await uploader.admission.reserve(allowsExpensiveNetwork: true)
        defer { person.release() }
        let runner = makeRunner(throttleInputs: { BackupThrottleInputs(usesMobileData: false) })
        let pass = Task { await runner.runUntilDrained() }
        try await waitUntilWaiting(uploader.admission)

        // The background window's expiry cancels the pass task.
        pass.cancel()
        let ended = await endsWithin(pass)
        person.release()
        _ = await pass.value

        XCTAssertTrue(ended, "the cancellation ended the wait at once")
        XCTAssertEqual(uploader.requests.count, 0)
        XCTAssertEqual(uploader.admission.waitingCount, 0, "the wait ended")
        XCTAssertNotEqual(state(of: entry), .completed)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0, "no try is used")
    }

    func testADeletedPhotoEndsItsWaitForTheNetworkWithoutAnUpload() async throws {
        let entry = seedEntry("deleted-while-waiting.jpg")
        let person = try await uploader.admission.reserve(allowsExpensiveNetwork: true)
        defer { person.release() }
        let runner = makeRunner(throttleInputs: { BackupThrottleInputs(usesMobileData: false) })
        let pass = Task { await runner.runUntilDrained() }
        try await waitUntilWaiting(uploader.admission)

        await runner.removeSources(kind: entry.source.kind, identifiers: [entry.source.identifier])
        // The person's upload still runs: only the removal can end the wait.
        let ended = await endsWithin(pass)
        person.release()
        _ = await pass.value

        XCTAssertTrue(ended, "the removal ended the wait at once")
        XCTAssertEqual(uploader.requests.count, 0, "a deleted photo never uploads")
        XCTAssertEqual(uploader.admission.waitingCount, 0, "the wait ended")
        XCTAssertNil(state(of: entry), "the row is gone")
    }

    func testAnExclusionSavedWhileTheTransferWaitsForTheNetworkStopsTheUpload() async throws {
        let entry = seedEntry("excluded-while-waiting.jpg")
        let events = SpyBackupItemEvents(queue: queueStore)
        let person = try await uploader.admission.reserve(allowsExpensiveNetwork: true)
        defer { person.release() }
        let runner = makeRunner(events: events, throttleInputs: { BackupThrottleInputs(usesMobileData: false) })
        let pass = Task { await runner.runUntilDrained() }
        try await waitUntilWaiting(uploader.admission)

        // The exclusion is saved without a call to the runner, so only the check after the wait can see it.
        events.excluded = [entry.source.identifier]
        person.release()
        await endWithin(pass, runner: runner)

        XCTAssertEqual(uploader.requests.count, 0, "an excluded photo never uploads")
        XCTAssertNil(state(of: entry), "an exclusion removes the row like a local deletion")
    }

    func testLeavingWiFiEndsAWaitForTheNetworkWithoutAnAttempt() async throws {
        let entry = seedEntry("wifi-left-while-waiting.jpg")
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(
                network: LibraryNetworkState(path: LibraryNetworkPath(isSatisfied: true, availableInterfaces: [.wifi])))
        )
        let person = try await uploader.admission.reserve(allowsExpensiveNetwork: true)
        defer { person.release() }
        let runner = makeRunner(
            throttleInputs: { BackupThrottleInputs(runtime: runtime.snapshot(), usesMobileData: false) },
            runtimeChanges: { runtime.updates() }
        )
        let pass = Task { await runner.runUntilDrained(mode: .eligibleOnly) }
        try await waitUntilWaiting(uploader.admission)

        runtime.update {
            $0.network = LibraryNetworkState(
                path: LibraryNetworkPath(
                    isSatisfied: true, usedInterfaces: [.other], availableInterfaces: [.other, .cellular]))
        }
        // The person's upload still runs: only the change of the network can end the wait.
        let ended = await endsWithin(pass)
        person.release()
        let progress = await pass.value

        XCTAssertTrue(ended, "the change of the network ended the wait")
        XCTAssertEqual(uploader.requests.count, 0)
        XCTAssertEqual(uploader.admission.waitingCount, 0, "the wait ended")
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .queuedForUpload)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertTrue(progress.isWaitingForWiFi)
        try await runner.checkCancellation()
    }

    func testATransferThatLeftWiFiDuringItsWaitDoesNotStartWhenTheNetworkIsFree() async throws {
        let entry = seedEntry("wifi-left-before-grant.jpg")
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(
                network: LibraryNetworkState(path: LibraryNetworkPath(isSatisfied: true, availableInterfaces: [.wifi])))
        )
        let person = try await uploader.admission.reserve(allowsExpensiveNetwork: true)
        defer { person.release() }
        // No pushed changes: only the check after the wait can see the new network.
        let runner = makeRunner(
            throttleInputs: { BackupThrottleInputs(runtime: runtime.snapshot(), usesMobileData: false) })
        let pass = Task { await runner.runUntilDrained(mode: .eligibleOnly) }
        try await waitUntilWaiting(uploader.admission)

        runtime.update {
            $0.network = LibraryNetworkState(
                path: LibraryNetworkPath(
                    isSatisfied: true, usedInterfaces: [.other], availableInterfaces: [.other, .cellular]))
        }
        person.release()
        await endWithin(pass, runner: runner)

        XCTAssertEqual(uploader.requests.count, 0, "no byte goes out on cellular data")
        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .queuedForUpload)
        XCTAssertEqual(row.attempts, 0, "no try is used")
    }

    func testATransferWhoseSettingChangedDuringItsWaitReservesAgainWithTheRightKindAndUsesNoTry() async throws {
        let entry = seedEntry("setting-changed-while-waiting.jpg")
        let setting = SettingBox(usesMobileData: true)
        // A running transfer that avoids expensive networks holds back the transfer that may use them.
        let running = try await uploader.admission.reserve(allowsExpensiveNetwork: false)
        defer { running.release() }
        let runner = makeRunner(throttleInputs: { BackupThrottleInputs(usesMobileData: setting.value) })
        let pass = Task { await runner.runUntilDrained() }
        try await waitUntilWaiting(uploader.admission)

        // Mobile data goes off while the transfer waits. It was reserved as one that may use cellular data.
        setting.set(false)
        running.release()
        await endWithin(pass, runner: runner)

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(
            uploader.requests.map(\.allowsExpensiveNetwork), [false],
            "the upload runs with the kind that the setting has now: no cellular access")
        XCTAssertEqual(uploader.reserveCalls, 2, "the first reservation ended unused and the next claim reserved again")
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0, "no try is used")
        XCTAssertEqual(uploader.uploadsWithoutTheirReservation, [])
    }

    /// True when the pass ends within `limit`.
    private func endsWithin(_ pass: Task<BackupSyncProgress, Never>, limit: Duration = .seconds(5)) async -> Bool {
        let clock = ContinuousClock()
        let start = clock.now
        let box = BackupProgressBox()
        let watcher = Task { box.set(await pass.value) }
        defer { watcher.cancel() }
        while clock.now - start < limit {
            if box.value != nil { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Waits for the pass; a pass that does not end within `limit` fails the test and is stopped.
    private func endWithin(_ pass: Task<BackupSyncProgress, Never>, runner: BackupSyncRunner) async {
        let ended = await endsWithin(pass)
        if !ended { await runner.stop() }
        XCTAssertTrue(ended, "the pass ended")
        _ = await pass.value
    }

    private func waitUntilWaiting(_ admission: UploadNetworkAdmission) async throws {
        let clock = ContinuousClock()
        let start = clock.now
        while admission.waitingCount == 0, clock.now - start < .seconds(10) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(admission.waitingCount, 1, "the transfer waits for its network reservation")
    }

    func testSustainedDiskPressureEndsPassRunnableNotFailed() async throws {
        // The volume stays full for the whole pass: no item can ever export.
        let a = seedEntry("a.jpg")
        let b = seedEntry("b.jpg")
        resolver.set(.diskPressure(times: .max), for: a.source.identifier)
        resolver.set(.diskPressure(times: .max), for: b.source.identifier)

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(progress.failed, 0, "a full disk must not manufacture permanent failures")
        XCTAssertEqual(uploader.requests.count, 0)
        XCTAssertEqual(state(of: a), .discovered, "rows stay runnable for the next pass")
        XCTAssertEqual(state(of: b), .discovered)
        let issue = try XCTUnwrap(
            BackupIssueRecord.decode(
                try queueStore.entry(for: a.source, revision: a.revision)?.lastError
            ))
        XCTAssertEqual(issue.kind, .deviceStorage)
        XCTAssertNotNil(issue.nextAttemptAt)
    }

    func testRequeueFailedResetsParkedRowsToRunnable() {
        let failed = seedEntry("stuck.jpg", state: .failed, attempts: 4)
        let done = seedEntry("done.jpg", state: .completed)

        let count = queueStore.requeueFailed(updatedAt: clock.now)

        XCTAssertEqual(count, 1, "only the failed row is requeued")
        XCTAssertEqual(state(of: failed), .discovered)
        XCTAssertEqual(
            try queueStore.entry(for: failed.source, revision: failed.revision)?.attempts, 0,
            "requeue grants a fresh retry budget")
        XCTAssertEqual(state(of: done), .completed, "terminal-success rows are untouched")
    }

    func testRequeueAndTheDefaultManualRetryKeepTheReason() throws {
        let reason = BackupIssueRecord(kind: .permission, detail: "denied").persistedValue
        func seedFailed(_ id: String) -> UploadBackupSyncQueueEntry {
            var entry = seedEntry(id, state: .failed, attempts: 8)
            entry.lastError = reason
            queueStore.upsert(entry)
            return entry
        }
        let requeued = seedFailed("requeued.jpg")
        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now), 1)
        let afterRequeue = try XCTUnwrap(queueStore.entry(for: requeued.source, revision: requeued.revision))
        XCTAssertEqual(afterRequeue.state, .discovered)
        XCTAssertEqual(afterRequeue.lastError, reason, "the photo keeps its place in the problem list")

        // A store without its own implementation uses the protocol's default.
        let retried = seedFailed("retried.jpg")
        let spyQueue = SpyQueueStore(inner: queueStore, log: BackupEventLog())
        XCTAssertGreaterThan(spyQueue.makeRetryableWorkEligible(updatedAt: clock.now), 0)
        let afterRetry = try XCTUnwrap(queueStore.entry(for: retried.source, revision: retried.revision))
        XCTAssertEqual(afterRetry.state, .discovered)
        XCTAssertEqual(afterRetry.lastError, reason, "Back Up Now keeps the reason")
    }

    private func makePipeline(resourceCoordinator: LibraryResourceCoordinator = .shared) -> UploadDedupePipeline {
        UploadDedupePipeline(
            store: identityStore,
            hasher: hasher,
            checker: checker,
            resourceCoordinator: resourceCoordinator,
            now: { [clock] in clock!.now }
        )
    }

    func testTransientNetworkClassification() {
        // These are the network's fault, not the item's to never park, and they drive concurrency backoff.
        for code in [
            URLError.networkConnectionLost, .timedOut, .notConnectedToInternet,
            .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed,
        ] {
            XCTAssertTrue(BackupSyncRunner.isTransientNetwork(URLError(code)), "\(code) must be transient-network")
        }
        // The Proton SDK may surface the same as an NSError in the URL-error domain.
        XCTAssertTrue(
            BackupSyncRunner.isTransientNetwork(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)))
        XCTAssertTrue(
            BackupSyncRunner.isTransientNetwork(
                UploadError.transport(code: NSURLErrorTimedOut, message: "timed out")))
        // Item-specific / non-network failures must not be treated as transient network.
        XCTAssertFalse(BackupSyncRunner.isTransientNetwork(URLError(.badURL)))
        XCTAssertFalse(BackupSyncRunner.isTransientNetwork(UploadError.backend("server said no")))
        XCTAssertFalse(BackupSyncRunner.isTransientNetwork(NSError(domain: "Other", code: NSURLErrorTimedOut)))
    }

    private func makeRunner(
        uploader: (any PhotoUploading)? = nil,
        // Production always wires a tag adder; the default spy mirrors that. Tests that
        // need the nil path pass an explicit `tagAdder: nil`.
        tagAdder: (any PhotoTagAdding)? = SpyTagAdder(),
        identityResolver: (any UploadIdentityResolving)? = nil,
        editReplacement: EditedPhotoReplacement? = nil,
        resolver: (any BackupResourceResolving)? = nil,
        queue: (any UploadBackupSyncQueueStore)? = nil,
        retry: BackupRetryPolicy = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 4),
        throttle: BackupThrottlePolicy = BackupThrottlePolicy(baseConcurrency: 2),
        uploadStallTimeout: TimeInterval = 180,
        uploadStallPollInterval: TimeInterval = 5,
        resourceCoordinator: LibraryResourceCoordinator = .shared,
        events: (any BackupItemEventSink)? = nil,
        throttleInputs: @Sendable @escaping () -> BackupThrottleInputs = { .unconstrained },
        runtimeChanges: (@Sendable () -> AsyncStream<LibraryRuntimeSnapshot>)? = nil,
        isStandaloneVideo: @escaping @Sendable (UploadSourceIdentity) -> Bool = { _ in false },
        schedulerClock: (any BackupSchedulerClock)? = nil,
        leavesOutMissingLivePhotoVideos: Bool = false,
        leavesOutMissingEditRecipes: Bool = false,
        localReadFailureHints: BackupLocalReadFailureHintStore? = nil,
        remoteCopyWaitJitter: @Sendable @escaping () -> Double = { 0 },
        primeLookahead: (window: Int, cadence: Int)? = nil
    ) -> BackupSyncRunner {
        var configuration = BackupSyncRunner.Configuration(
            uploadStallTimeout: uploadStallTimeout,
            uploadStallPollInterval: uploadStallPollInterval,
            retry: retry,
            throttle: throttle,
            leavesOutMissingLivePhotoVideos: leavesOutMissingLivePhotoVideos,
            leavesOutMissingEditRecipes: leavesOutMissingEditRecipes
        )
        if let primeLookahead {
            configuration.primeWindow = primeLookahead.window
            configuration.primeCadence = primeLookahead.cadence
        }
        return BackupSyncRunner(
            queue: queue ?? queueStore,
            preflight: preflight,
            resolver: resolver ?? self.resolver,
            identityResolver: identityResolver ?? makePipeline(resourceCoordinator: resourceCoordinator),
            uploader: uploader ?? self.uploader,
            tagAdder: tagAdder,
            editReplacement: editReplacement,
            resourceCoordinator: resourceCoordinator,
            configuration: configuration,
            throttleInputs: throttleInputs,
            runtimeChanges: runtimeChanges,
            isStandaloneVideo: isStandaloneVideo,
            clock: schedulerClock ?? clock,
            events: events,
            localReadFailureHints: localReadFailureHints,
            now: { [clock] in clock!.now },
            remoteCopyWaitJitter: remoteCopyWaitJitter
        )
    }

    func testStalledUploadIsCancelledAndRetriedWithoutParkingItem() async throws {
        let entry = seedEntry("stalled.jpg")
        let stalledUploader = StallOnceUploader()
        let runner = makeRunner(
            uploader: stalledUploader,
            uploadStallTimeout: 0.05,
            uploadStallPollInterval: 0.01
        )

        let progress = await runner.runUntilDrained()

        XCTAssertEqual(stalledUploader.cancellations, 1)
        XCTAssertEqual(stalledUploader.uploadAttempts, 2)
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(progress.failed, 0, "a stalled transport is retryable, not an item failure")
    }

    func testTimeoutJoinsNativeCancellationAndUploadBeforeRetry() async throws {
        let entry = seedEntry("timeout-join.jpg")
        let stalledUploader = NonCooperativeBackupUploader()
        let runner = makeRunner(
            uploader: stalledUploader,
            uploadStallTimeout: 0.05,
            uploadStallPollInterval: 0.01
        )
        let drainReturned = BackupUploadTestLatch()
        let drain = Task {
            let progress = await runner.runUntilDrained()
            await drainReturned.signal()
            return progress
        }

        await stalledUploader.uploadStarted.wait()
        await stalledUploader.cancelStarted.wait()
        await Task.yield()
        XCTAssertEqual(stalledUploader.cancellations, 1)
        let returnedBeforeNativeCancel = await drainReturned.isSignaled()
        XCTAssertFalse(returnedBeforeNativeCancel)
        XCTAssertEqual(
            state(of: entry), .uploading,
            "timeout must not requeue while native cancellation and upload remain blocked")

        await stalledUploader.cancelRelease.signal()
        await Task.yield()
        let returnedBeforeUploadSettlement = await drainReturned.isSignaled()
        XCTAssertFalse(returnedBeforeUploadSettlement)
        XCTAssertEqual(
            state(of: entry), .uploading,
            "native cancellation alone must not release the uploading row")

        await stalledUploader.uploadRelease.signal()
        _ = await drain.value

        let returnedAfterSettlement = await drainReturned.isSignaled()
        XCTAssertTrue(returnedAfterSettlement)
        XCTAssertEqual(stalledUploader.cancellations, 1, "timeout must issue one native cancellation")
        XCTAssertEqual(stalledUploader.uploadAttempts, 1, "the late uid is a committed upload: no second upload")
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testUploadRaceReportsOnlyTheCallThatDecidedIt() async throws {
        let uid = testUID("decided.jpg")
        let race = BackupUploadRace()

        XCTAssertTrue(race.resolve(.success(uid)), "the first resolution decides the race")
        XCTAssertFalse(race.resolve(.timedOut), "a timeout after a success must not claim the race")
        XCTAssertFalse(race.resolve(.cancelled))
        XCTAssertFalse(race.resolve(.failure(UploadError.backend("late"))))

        guard case .success(let decided) = await race.wait() else {
            return XCTFail("the first resolution must stay")
        }
        XCTAssertEqual(decided, uid)
    }

    func testUploadRaceKeepsATimeoutAgainstALateSuccessAndTheOwnerOfItCancels() async throws {
        let race = BackupUploadRace()

        XCTAssertTrue(race.resolve(.timedOut))
        XCTAssertFalse(race.resolve(.success(testUID("late.jpg"))))
        XCTAssertFalse(race.resolve(.timedOut), "a second timeout does not decide the race again")

        guard case .timedOut = await race.wait() else {
            return XCTFail("the first resolution must stay")
        }
        XCTAssertTrue(race.requestCancellation(), "a timed-out race still needs its native cancellation")
    }

    func testTaskCancellationJoinsNativeCancellationAndUploadBeforeReversion() async throws {
        let entry = seedEntry("task-cancel-join.jpg")
        let stalledUploader = NonCooperativeBackupUploader()
        let runner = makeRunner(uploader: stalledUploader, uploadStallTimeout: 60, uploadStallPollInterval: 5)
        let drainReturned = BackupUploadTestLatch()
        let drain = Task {
            let progress = await runner.runUntilDrained()
            await drainReturned.signal()
            return progress
        }

        await stalledUploader.uploadStarted.wait()
        drain.cancel()
        await stalledUploader.cancelStarted.wait()
        await Task.yield()
        XCTAssertEqual(stalledUploader.cancellations, 1)
        let returnedBeforeNativeCancel = await drainReturned.isSignaled()
        XCTAssertFalse(returnedBeforeNativeCancel)
        XCTAssertEqual(
            state(of: entry), .uploading,
            "task cancellation must not requeue while native cancellation and upload remain blocked")

        await stalledUploader.cancelRelease.signal()
        await Task.yield()
        let returnedBeforeUploadSettlement = await drainReturned.isSignaled()
        XCTAssertFalse(returnedBeforeUploadSettlement)
        XCTAssertEqual(
            state(of: entry), .uploading,
            "task cancellation must join the upload after native cancellation returns")

        await stalledUploader.uploadRelease.signal()
        _ = await drain.value

        let returnedAfterSettlement = await drainReturned.isSignaled()
        XCTAssertTrue(returnedAfterSettlement)
        XCTAssertEqual(stalledUploader.cancellations, 1, "task cancellation must issue one native cancellation")
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testStopJoinsNativeCancellationAndUploadBeforeReversion() async throws {
        let entry = seedEntry("stop-join.jpg")
        let stalledUploader = NonCooperativeBackupUploader()
        let runner = makeRunner(uploader: stalledUploader, uploadStallTimeout: 60, uploadStallPollInterval: 5)
        let drainReturned = BackupUploadTestLatch()
        let stopReturned = BackupUploadTestLatch()
        let drain = Task {
            let progress = await runner.runUntilDrained()
            await drainReturned.signal()
            return progress
        }

        await stalledUploader.uploadStarted.wait()
        let stop = Task {
            await runner.stop()
            await stopReturned.signal()
        }
        await stalledUploader.cancelStarted.wait()
        await Task.yield()
        XCTAssertEqual(stalledUploader.cancellations, 1)
        let stopReturnedBeforeNativeCancel = await stopReturned.isSignaled()
        let drainReturnedBeforeNativeCancel = await drainReturned.isSignaled()
        XCTAssertFalse(stopReturnedBeforeNativeCancel)
        XCTAssertFalse(drainReturnedBeforeNativeCancel)
        XCTAssertEqual(
            state(of: entry), .uploading,
            "stop must not requeue while native cancellation and upload remain blocked")

        await stalledUploader.cancelRelease.signal()
        await Task.yield()
        let stopReturnedBeforeUploadSettlement = await stopReturned.isSignaled()
        let drainReturnedBeforeUploadSettlement = await drainReturned.isSignaled()
        XCTAssertFalse(stopReturnedBeforeUploadSettlement)
        XCTAssertFalse(drainReturnedBeforeUploadSettlement)
        XCTAssertEqual(
            state(of: entry), .uploading,
            "stop must join the upload after native cancellation returns")

        await stalledUploader.uploadRelease.signal()
        await stop.value
        _ = await drain.value

        let stopReturnedAfterSettlement = await stopReturned.isSignaled()
        let drainReturnedAfterSettlement = await drainReturned.isSignaled()
        XCTAssertTrue(stopReturnedAfterSettlement)
        XCTAssertTrue(drainReturnedAfterSettlement)
        XCTAssertEqual(stalledUploader.cancellations, 1, "stop must issue one native cancellation")
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testAnUploadThatReturnsItsUidAfterTheCancelWonTheRaceSettlesAsUploaded() async throws {
        let name = "committed-then-cancelled.jpg"
        let entry = seedEntry(name)
        let gated = CommitThenGateUploader(gatedName: name)
        let identity = RecordFailingIdentityResolver(inner: makePipeline(), failures: 0)
        let events = SpyBackupItemEvents(queue: queueStore)
        let runner = makeRunner(
            uploader: gated, identityResolver: identity, uploadStallTimeout: 60, uploadStallPollInterval: 5,
            events: events)
        let drain = Task { await runner.runUntilDrained() }

        await gated.committed.wait()
        drain.cancel()
        // The native cancellation runs only after the cancel decided the race, so the uid arrives after the decision.
        await gated.cancelled.wait()
        await gated.returnGate.signal()
        _ = await drain.value

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(queueStore.summary()!.uploaded, 1)
        XCTAssertEqual(gated.uploads, [name], "Proton has the photo: no second upload")
        XCTAssertEqual(gated.cancellations, 1)
        XCTAssertEqual(identity.recordCalls, 1)
        XCTAssertEqual(identityStore.record(for: entry.source)?.remoteLinkID, testUID(name).nodeID)
        let handoffs = events.events.filter {
            if case .handoff(_, _, .uploaded, _) = $0 { return true }
            return false
        }
        XCTAssertEqual(handoffs.count, 1)
    }

    func testExplicitStopRetainsCancellationWhenTheCommittedUploadReturnsSuccessfully() async throws {
        let name = "committed-before-stop.jpg"
        let entry = seedEntry(name)
        let gated = CommitThenGateUploader(gatedName: name)
        let identity = RecordFailingIdentityResolver(inner: makePipeline(), failures: 0)
        let runner = makeRunner(
            uploader: gated, identityResolver: identity, uploadStallTimeout: 60, uploadStallPollInterval: 5)
        let drain = Task { await runner.runUntilDrained() }
        await gated.committed.wait()
        let stopping = Task { await runner.stop() }
        await gated.cancelled.wait()
        await gated.returnGate.signal()
        await stopping.value
        _ = await drain.value

        do {
            try await runner.checkCancellation()
            XCTFail("explicit Stop retains its signal when the committed upload succeeds")
        } catch { XCTAssertTrue(UploadError.isCancellation(error)) }
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(queueStore.summary()!.uploaded, 1)
        XCTAssertEqual(gated.uploads, [name], "a committed upload must not repeat")
        XCTAssertEqual(gated.cancellations, 1)
        XCTAssertEqual(identity.recordCalls, 1)
        XCTAssertEqual(identityStore.record(for: entry.source)?.remoteLinkID, testUID(name).nodeID)
    }

    func testAnUploadThatReturnsItsUidAfterTheWatchdogTimedOutSettlesWithoutASecondUpload() async throws {
        let name = "committed-then-stalled.jpg"
        let entry = seedEntry(name)
        let gated = CommitThenGateUploader(gatedName: name)
        let identity = RecordFailingIdentityResolver(inner: makePipeline(), failures: 0)
        let runner = makeRunner(
            uploader: gated, identityResolver: identity, uploadStallTimeout: 0.05, uploadStallPollInterval: 0.01)
        let drain = Task { await runner.runUntilDrained() }

        await gated.committed.wait()
        await gated.cancelled.wait()
        await gated.returnGate.signal()
        let progress = await drain.value

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(gated.uploads, [name], "a timeout must not upload a committed photo again")
        XCTAssertEqual(gated.cancellations, 1)
        XCTAssertEqual(identity.recordCalls, 1)
        XCTAssertEqual(progress.failed, 0)
    }

    func testAKeptUidWhoseManifestWriteIsCancelledSettlesOnTheNextPassWithoutASecondUpload() async throws {
        let name = "kept-then-record-cancelled.jpg"
        let entry = seedEntry(name)
        let gated = CommitThenGateUploader(gatedName: name)
        let identity = RecordFailingIdentityResolver(inner: makePipeline(), failures: 1, failure: CancellationError())
        let runner = makeRunner(
            uploader: gated, identityResolver: identity, uploadStallTimeout: 60, uploadStallPollInterval: 5)
        let drain = Task { await runner.runUntilDrained() }

        await gated.committed.wait()
        drain.cancel()
        await gated.cancelled.wait()
        await gated.returnGate.signal()
        _ = await drain.value

        XCTAssertEqual(state(of: entry), .needsRemoteReconciliation, "the receipt keeps the committed uid")
        XCTAssertEqual(
            try queueStore.entry(for: entry.source, revision: entry.revision)?.remoteCommitReconciliation?.receipt
                .remoteLinkID, testUID(name).nodeID)

        checker.linkVisibilityByID[testUID(name).nodeID] = .init(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        _ = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(gated.uploads, [name], "the next pass settles the receipt without a second upload")
        XCTAssertEqual(identity.recordCalls, 2)
        XCTAssertEqual(identityStore.record(for: entry.source)?.remoteLinkID, testUID(name).nodeID)
    }

    func testALivePhotoVideoThatReturnsItsUidAfterTheCancelWonTheRaceSettlesTheCompound() async throws {
        let entry = seedEntry("kept-live.heic")
        resolver.setSecondaries(["kept-live.mov"], for: entry.source.identifier)
        let gated = CommitThenGateUploader(gatedName: "kept-live.mov")
        let identity = RecordFailingIdentityResolver(inner: makePipeline(), failures: 0)
        let runner = makeRunner(
            uploader: gated, identityResolver: identity, uploadStallTimeout: 60, uploadStallPollInterval: 5)
        let drain = Task { await runner.runUntilDrained() }

        await gated.committed.wait()
        drain.cancel()
        await gated.cancelled.wait()
        await gated.returnGate.signal()
        _ = await drain.value

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(gated.uploads, ["kept-live.heic", "kept-live.mov"])
        XCTAssertEqual(gated.cancellations, 1)
        XCTAssertEqual(identity.recordCalls, 2, "the photo and its video are each recorded once")
        let video = UploadSourceIdentity(
            kind: entry.source.kind, identifier: entry.source.identifier, resource: .livePairedVideo)
        XCTAssertEqual(identityStore.record(for: video)?.remoteLinkID, testUID("kept-live.mov").nodeID)
        XCTAssertEqual(stateStore.record(for: entry.source, revision: entry.revision)?.isComplete, true)
    }

    func testAKeptLivePhotoStillWhoseVideoIsCancelledUploadsOnlyTheVideoOnTheNextPass() async throws {
        let entry = seedEntry("kept-still.heic")
        resolver.setSecondaries(["kept-still.mov"], for: entry.source.identifier)
        let gated = CommitThenGateUploader(gatedName: "kept-still.heic")
        let runner = makeRunner(uploader: gated, uploadStallTimeout: 60, uploadStallPollInterval: 5)
        let drain = Task { await runner.runUntilDrained() }

        await gated.committed.wait()
        drain.cancel()
        await gated.cancelled.wait()
        await gated.returnGate.signal()
        _ = await drain.value

        XCTAssertEqual(state(of: entry), .queuedForUpload, "the video still has to upload")
        XCTAssertEqual(gated.uploads, ["kept-still.heic"])
        XCTAssertEqual(identityStore.record(for: entry.source)?.remoteLinkID, testUID("kept-still.heic").nodeID)

        _ = await runner.runUntilDrained()

        XCTAssertEqual(gated.uploads, ["kept-still.heic", "kept-still.mov"], "the photo must not upload again")
        let backedUp = state(of: entry)
        XCTAssertTrue(backedUp == .completed || backedUp == .alreadyBackedUp, "got \(String(describing: backedUp))")
        XCTAssertEqual(stateStore.record(for: entry.source, revision: entry.revision)?.isComplete, true)
    }

    func testACancelBeforeTheUploadReturnedStillRequeuesTheRow() async throws {
        let entry = seedEntry("cancelled-before-commit.jpg")
        let running = RunningUntilCancelledUploader()
        let identity = RecordFailingIdentityResolver(inner: makePipeline(), failures: 0)
        let runner = makeRunner(uploader: running, identityResolver: identity)
        let drain = Task { await runner.runUntilDrained() }

        await running.started.wait()
        drain.cancel()
        _ = await drain.value

        XCTAssertEqual(running.cancellations, 1)
        XCTAssertEqual(state(of: entry), .queuedForUpload)
        XCTAssertEqual(identity.recordCalls, 0)
        XCTAssertNil(identityStore.record(for: entry.source)?.remoteLinkID)
    }

    func testALateUidOfARemovedSourceKeepsTheCancellationAndThePassGoesOn() async throws {
        let removedName = "removed-then-committed.jpg"
        let removed = seedEntry(removedName, ageSeconds: 600)
        let next = seedEntry("after-the-removal.jpg")
        let gated = CommitThenGateUploader(gatedName: removedName)
        let runner = makeRunner(
            uploader: gated, throttle: BackupThrottlePolicy(baseConcurrency: 1), uploadStallTimeout: 60,
            uploadStallPollInterval: 5)
        let drain = Task { await runner.runUntilDrained() }

        await gated.committed.wait()
        let removal = Task {
            await runner.removeSources(kind: removed.source.kind, identifiers: [removed.source.identifier])
        }
        await gated.cancelled.wait()
        await gated.returnGate.signal()
        _ = await removal.value
        let progress = await drain.value

        XCTAssertNil(try queueStore.entry(for: removed.source, revision: removed.revision))
        XCTAssertNil(identityStore.record(for: removed.source)?.remoteLinkID)
        XCTAssertEqual(state(of: next), .completed, "the removal must not end the pass")
        XCTAssertEqual(progress.failed, 0)
    }

    func testALateUidOfARemovedSourceAfterATimeoutKeepsTheTimeoutAndThePassGoesOn() async throws {
        let removedName = "removed-after-stall.jpg"
        let removed = seedEntry(removedName, ageSeconds: 600)
        let next = seedEntry("after-the-stall.jpg")
        let gated = CommitThenGateUploader(gatedName: removedName)
        let runner = makeRunner(
            uploader: gated, throttle: BackupThrottlePolicy(baseConcurrency: 1), uploadStallTimeout: 0.05,
            uploadStallPollInterval: 0.01)
        let drain = Task { await runner.runUntilDrained() }

        await gated.committed.wait()
        await gated.cancelled.wait()
        let removal = Task {
            await runner.removeSources(kind: removed.source.kind, identifiers: [removed.source.identifier])
        }
        let rowRemoved = await pollUntil {
            queueEntryForTesting(in: queueStore, source: removed.source, revision: removed.revision) == nil
        }
        await gated.returnGate.signal()
        _ = await removal.value
        let progress = await drain.value

        XCTAssertTrue(rowRemoved)
        XCTAssertNil(try queueStore.entry(for: removed.source, revision: removed.revision))
        XCTAssertNil(identityStore.record(for: removed.source)?.remoteLinkID)
        XCTAssertEqual(state(of: next), .completed, "the removal must not end the pass")
        XCTAssertEqual(progress.failed, 0)
    }

    func testStopAfterUploadDecisionSettlesClaimBeforeRevertingQueueRow() async throws {
        let entry = seedEntry("stop-after-resolve.jpg")
        let identityResolver = StopAfterResolveIdentityResolver()
        let runner = makeRunner(identityResolver: identityResolver)
        let drain = Task { await runner.runUntilDrained() }

        while !(await identityResolver.hasStarted()) {
            await Task.yield()
        }
        await runner.stop()
        await identityResolver.resumeResolve()
        let progress = await drain.value
        let settlementCount = await identityResolver.settlementCount()

        XCTAssertEqual(settlementCount, 1)
        XCTAssertEqual(state(of: entry), .discovered)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertFalse(progress.isRunning)
    }

    func testManifestFailureAfterRemoteCommitReconcilesWithoutSecondUpload() async throws {
        let entry = seedEntry("committed-before-manifest.jpg")
        let pipeline = makePipeline()
        let failing = RecordFailingIdentityResolver(inner: pipeline, failures: 2)

        _ = await makeRunner(identityResolver: failing).runUntilDrained(mode: .eligibleOnly)

        let pending = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(pending.state, .needsRemoteReconciliation)
        XCTAssertNotNil(pending.remoteCommitReconciliation)
        XCTAssertEqual(pending.remoteCommitReconciliation?.descriptor?.source, entry.source)
        XCTAssertEqual(pending.remoteCommitReconciliation?.descriptor?.filename, entry.originalFilename)
        XCTAssertEqual(pending.remoteCommitReconciliation?.descriptor?.fileSize, entry.byteCount)
        XCTAssertEqual(pending.remoteCommitReconciliation?.queueBinding?.source, entry.source)
        XCTAssertEqual(pending.remoteCommitReconciliation?.queueBinding?.revision, entry.revision)
        XCTAssertEqual(uploader.requests.count, 1, "the server commit happened exactly once")

        clock.advance(by: 2)
        _ = await makeRunner(identityResolver: pipeline).runUntilDrained(mode: .eligibleOnly)
        let notDue = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(notDue.remoteCommitReconciliation, pending.remoteCommitReconciliation)
        XCTAssertEqual(notDue.updatedAt, pending.updatedAt)
        XCTAssertGreaterThan(notDue.updatedAt, clock.now, "metadata retry must respect the backoff floor")
        XCTAssertEqual(uploader.requests.count, 1)
        clock.advance(by: max(0, notDue.updatedAt.timeIntervalSince(clock.now)))
        let progress = await makeRunner(identityResolver: pipeline).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(uploader.requests.count, 1, "reconciliation must never upload committed bytes again")
        XCTAssertNil(try queueStore.entry(for: entry.source, revision: entry.revision)?.remoteCommitReconciliation)
    }

    func testAReplayedReceiptDoesNotSettleADeletedMain() async throws {
        uploader = MockUploader(workDuration: .zero, deliverProgress: false)
        let entry = seedEntry("receipt.jpg")
        let failing = RecordFailingIdentityResolver(inner: makePipeline(), failures: 2)
        _ = await makeRunner(identityResolver: failing).runUntilDrained(mode: .eligibleOnly)
        let receipt = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(receipt.state, .needsRemoteReconciliation)
        let uid = try XCTUnwrap(receipt.remoteCommitReconciliation?.receipt.uid)
        checker.linkVisibilityByID[uid.nodeID] = .some(nil)
        clock.advance(by: max(0, receipt.updatedAt.timeIntervalSince(clock.now)) + 60)

        let progress = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(progress.uploaded + progress.alreadyBackedUp, 0)
        XCTAssertEqual(uploader.requests.map(\.name), ["receipt.jpg"])
        XCTAssertTrue([.needsRemoteReconciliation, .discovered].contains(try XCTUnwrap(state(of: entry))))
    }

    func testBackUpAgainRecoversAPurgedMainAfterItsManifestAndReceiptWereSaved() async throws {
        uploader = MockUploader(workDuration: .zero, deliverProgress: false)
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "/backup/receipt.jpg")
        let entry = seedEntry("receipt.jpg", source: source)
        let pipeline = makePipeline()
        let failing = RecordFailingIdentityResolver(inner: pipeline, failures: 2)
        _ = await makeRunner(identityResolver: failing).runUntilDrained(mode: .eligibleOnly)
        let pending = try XCTUnwrap(queueStore.entry(for: source, revision: entry.revision))
        let committed = try XCTUnwrap(pending.remoteCommitReconciliation)
        let resource = try await resolver.resolve(entry)
        let descriptor = try XCTUnwrap(resource).descriptor
        try await pipeline.recordUploaded(
            descriptor, identity: committed.identity, remoteVolumeID: committed.receipt.remoteVolumeID,
            remoteLinkID: committed.receipt.remoteLinkID)
        checker.linkVisibilityByID[committed.receipt.remoteLinkID] = .some(nil)
        checker.deletionMetadata = .init(states: [:], complete: true)
        clock.advance(by: max(0, pending.updatedAt.timeIntervalSince(clock.now)) + 1)

        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        guard case .found(let parked) = try queueStore.decisionEntry(for: source, revision: entry.revision) else {
            return XCTFail("The purged main must have a parked queue row")
        }
        XCTAssertTrue(parked.acceptsDeletionChoice(.backUpAgain))
        XCTAssertEqual(uploader.requests.count, 1)
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: tempDir))
        try DeletionDecisionReplay.record(
            .backUpAgain(entry.revision), revisions: [entry.revision], for: source,
            queue: queueStore, journal: journal, at: clock.now)
        let retrying = UploadDedupePipeline(
            store: identityStore, hasher: hasher, checker: checker, replacementJournal: journal,
            now: { [clock] in clock!.now })

        let result = await makeRunner(identityResolver: retrying).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(result.uploaded, 1)
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["receipt.jpg", "receipt.jpg"])
    }

    func testARelaunchDoesNotSettleALivePhotoFromAManifestWhoseVideoIsGone() async throws {
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "/backup/live.heic")
        let entry = seedEntry("live.heic", source: source)
        resolver.setSecondaries(["live.mov"], for: source.identifier)
        let resource = try await resolver.resolve(entry)
        let resolved = try XCTUnwrap(resource)
        let video = try XCTUnwrap(resolved.secondaries.first).descriptor.relatedTo(mainRemoteLinkID: "main")
        let original = makePipeline()
        let mainIdentity = try await original.resolve(resolved.descriptor).identity
        try await original.recordUploaded(
            resolved.descriptor, identity: mainIdentity, remoteVolumeID: "vol", remoteLinkID: "main")
        let videoIdentity = try await original.resolve(video).identity
        try await original.recordUploaded(video, identity: videoIdentity, remoteVolumeID: "vol", remoteLinkID: "video")
        checker.linkVisibilityByID["main"] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        checker.linkVisibilityByID["video"] = .some(nil)

        let progress = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(progress.uploaded + progress.alreadyBackedUp, 0)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertTrue([.discovered, .queuedForUpload].contains(try XCTUnwrap(state(of: entry))))

        let replacementID = "replacement-video"
        checker.linkVisibilityByID[replacementID] = .init(
            isActive: true, mainPhotoLinkID: "main", hasExplicitState: true)
        checker.remoteItemsByNameHash[videoIdentity.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: videoIdentity.nameHash, contentHash: videoIdentity.contentHash,
                linkState: .active, linkID: replacementID)
        ]
        let pending = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        clock.advance(by: max(0, pending.updatedAt.timeIntervalSince(clock.now)) + 1)

        let retried = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(retried.backedUp, 1)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(identityStore.record(for: video.source)?.remoteLinkID, replacementID)
    }

    private func seedEntry(
        _ id: String,
        state: UploadBackupSyncQueueState = .discovered,
        attempts: Int = 0,
        ageSeconds: TimeInterval = 60,
        revisionOffset: Int64 = 0,
        lastError: String? = nil,
        source: UploadSourceIdentity? = nil
    ) -> UploadBackupSyncQueueEntry {
        let entry = UploadBackupSyncQueueEntry(
            source: source ?? .file(URL(fileURLWithPath: "/backup/\(id)")),
            // A nonzero offset queues the same source again under a new revision, as a rescan does.
            revision: UploadBackupRevision(
                rawValue: UploadBackupRevision(date: resolver.defaultModified).rawValue + revisionOffset),
            originalFilename: id,
            byteCount: 4,
            state: state,
            attempts: attempts,
            lastError: lastError,
            updatedAt: clock.now.addingTimeInterval(-ageSeconds)
        )
        queueStore.upsert(entry)
        return entry
    }

    /// The (nameHash, contentHash) pair the pipeline will compute for a standard resolved entry.
    private func expectedHashes(id: String) -> (nameHash: String, contentHash: String) {
        let path = URL(fileURLWithPath: "/backup/\(id)").standardizedFileURL.path
        return ("nh(\(id))", expectedContentHash(path: path))
    }

    private func expectedContentHash(path: String) -> String {
        storageFaultContentHash(path: path)
    }

    private func state(of entry: UploadBackupSyncQueueEntry) -> UploadBackupSyncQueueState? {
        queueEntryForTesting(in: queueStore, source: entry.source, revision: entry.revision)?.state
    }

    /// The index issue that the queue stores is part of the progress that the pass reports once it has read the queue
    /// (#1154).
    func testAStoredIndexIssueIsReportedInTheProgressOfThePass() async throws {
        let issue = BackupIssueRecord(kind: .remoteService, detail: "stored")
        XCTAssertTrue(queueStore.setRuntimeIssue(issue, for: .remoteIndexPreparation))
        _ = seedEntry("waiting.jpg")
        let runner = makeRunner()
        let recorder = BackupProgressRecorder()
        await runner.setOnProgress { recorder.append($0) }

        _ = await runner.runUntilDrained()

        XCTAssertTrue(
            recorder.snapshots.contains { $0.remoteIndexPreparationIssue == issue && $0.remoteIndexPreparationFailed },
            "a pass reports the stored issue before it prepares the index")
    }

    func testRemoteIndexPreparationFailureLeavesQueueRunnableAndFailsClosed() async throws {
        let entry = seedEntry("waiting.jpg")
        let runner = makeRunner(identityResolver: PreparationFailingIdentityResolver(inner: makePipeline()))

        let progress = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .discovered)
        XCTAssertTrue(progress.remoteIndexPreparationFailed)
        XCTAssertEqual(progress.remoteIndexPreparation?.completed, 10)
        // A backend error proves no temporary Proton failure, so the status never says "Waiting for Proton".
        XCTAssertEqual(progress.remoteIndexPreparationIssue?.kind, .unknown)
        var persistedIssue = try XCTUnwrap(queueStore.runtimeIssueForTesting(for: .remoteIndexPreparation))
        XCTAssertEqual(persistedIssue.kind, .unknown)
        XCTAssertEqual(persistedIssue.automaticRetryAttempt, 1)
        XCTAssertEqual(persistedIssue.nextAttemptAt, clock.now.addingTimeInterval(1))
        XCTAssertTrue(uploader.requests.isEmpty)

        let secondFailure = makeRunner(
            identityResolver: PreparationFailingIdentityResolver(
                inner: makePipeline(), error: UploadError.internalFailure(.duplicateIndexNotSaved)))
        _ = await secondFailure.runUntilDrained()
        persistedIssue = try XCTUnwrap(queueStore.runtimeIssueForTesting(for: .remoteIndexPreparation))
        XCTAssertEqual(persistedIssue.automaticRetryAttempt, 2)
        XCTAssertEqual(persistedIssue.nextAttemptAt, clock.now.addingTimeInterval(2))

        let retry = makeRunner()
        let recovered = await retry.runUntilDrained()
        XCTAssertNil(queueStore.runtimeIssueForTesting(for: .remoteIndexPreparation))
        XCTAssertEqual(recovered.uploaded, 1)
    }

    /// The start of a wait lives on queue rows only: nothing reads it from the stored index preparation issue.
    func testATemporaryProtonFailureOfTheIndexPreparationStoresNoWaitStart() async throws {
        _ = seedEntry("waiting.jpg")
        let failing = UploadError.retryableBackend(code: 503, message: "unavailable")
        for expectedAttempt in 1...2 {
            let runner = makeRunner(
                identityResolver: PreparationFailingIdentityResolver(inner: makePipeline(), error: failing))
            let progress = await runner.runUntilDrained()
            let persisted = try XCTUnwrap(queueStore.runtimeIssueForTesting(for: .remoteIndexPreparation))
            XCTAssertEqual(persisted.kind, .remoteService)
            XCTAssertEqual(persisted.automaticRetryAttempt, expectedAttempt)
            XCTAssertNil(persisted.waitingSince)
            XCTAssertNil(progress.remoteIndexPreparationIssue?.waitingSince)
        }
    }

    func testManualRetryClearsPersistedRemoteIndexBackoff() async throws {
        XCTAssertTrue(
            queueStore.setRuntimeIssue(
                BackupIssueRecord(
                    kind: .remoteService,
                    detail: "temporarily unavailable",
                    nextAttemptAt: clock.now.addingTimeInterval(64),
                    automaticRetryAttempt: 7
                ),
                for: .remoteIndexPreparation
            ))

        let changed = await makeRunner().makeRetryableWorkEligibleNow()

        XCTAssertEqual(changed, 1)
        XCTAssertNil(queueStore.runtimeIssueForTesting(for: .remoteIndexPreparation))
    }

    func testRunRequeuesStaleActiveRowsAndProcessesThem() async throws {
        let log = BackupEventLog()
        let spyQueue = SpyQueueStore(inner: queueStore, log: log)
        let stuckUploading = seedEntry("stuck-upload.jpg", state: .uploading)
        let stuckChecking = seedEntry("stuck-check.jpg", state: .checking)

        let runner = makeRunner(queue: spyQueue)
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(log.events.first, "queue.requeueStaleActive", "recovery must run before any draining")
        XCTAssertEqual(state(of: stuckUploading), .completed)
        XCTAssertEqual(state(of: stuckChecking), .completed)
        XCTAssertEqual(uploader.requests.count, 2)
        XCTAssertEqual(progress.uploaded, 2)
        XCTAssertEqual(progress.backedUp, 2)
        XCTAssertFalse(progress.isRunning)
    }

    func testMissingPhotoLibrarySourceRequestsPersistentCatalogRecoveryAfterThreeReportedMissingChecks() async throws {
        let info = PhotoBackupAssetInfo(
            localIdentifier: "reported-missing-photo", creationDate: resolver.defaultModified,
            modificationDate: resolver.defaultModified, pixelWidth: 10, pixelHeight: 10,
            durationSeconds: 0, isLivePhoto: false, isVideo: false,
            resources: [.init(role: .originalPhoto, originalFilename: "missing.jpg", mimeType: "image/jpeg")])
        let candidate = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: info))
        let catalog = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(
                url: tempDir.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
        defer { catalog.close() }
        XCTAssertTrue(catalog.upsertBatch([PhotoLibraryCatalogMapper.entry(for: info, observedAt: clock.now)]))
        let entry = UploadBackupSyncQueueEntry(
            source: candidate.snapshot.source, revision: candidate.snapshot.revision,
            originalFilename: candidate.originalFilename, updatedAt: clock.now)
        XCTAssertTrue(queueStore.upsert(entry))
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: queueStore)
        let sync = PhotoLibraryCatalogSync(store: catalog)
        try await sync.reconcileMissingSources(engine: engine)
        XCTAssertEqual(catalog.reconciledMissingSourceGeneration(), 0)
        resolver.set(
            .failure(photoKitFailure(.missingResource, for: "missing.jpg"), times: 4),
            for: entry.source.identifier)
        let runner = makeRunner()
        for wait in [3600.0, 7200, 14_400] {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            XCTAssertEqual(queueStore.missingSourceDiscardGeneration(), 0)
            clock.advance(by: wait)
        }
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let terminal = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(terminal.state, .sourceMissing)
        XCTAssertEqual(queueStore.missingSourceDiscardGeneration(), 0)
        try await sync.reconcileMissingSources(engine: engine)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision), terminal)
        XCTAssertEqual(catalog.reconciledMissingSourceGeneration(), 0)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 4, "Recovery reads only local stores")
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testMissingPhotoLibrarySourceRequestsPersistentCatalogRecovery() async throws {
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "reported-missing-photo")
        let entry = UploadBackupSyncQueueEntry(
            source: source, revision: UploadBackupRevision(date: resolver.defaultModified),
            originalFilename: "missing.jpg", updatedAt: clock.now)
        XCTAssertTrue(queueStore.upsert(entry))
        resolver.set(.missing, for: source.identifier)
        let progress = await makeRunner().runUntilDrained()
        XCTAssertNil(try queueStore.entry(for: source, revision: entry.revision))
        XCTAssertEqual(progress.total, 0)
        XCTAssertEqual(queueStore.missingSourceDiscardGeneration(), 1)
        _ = await makeRunner().runUntilDrained()
        XCTAssertEqual(queueStore.missingSourceDiscardGeneration(), 1)
        XCTAssertEqual(uploader.requests.count, 0)
    }

    func testSourceMissingIsRemovedWithoutFailure() async throws {
        let entry = seedEntry("gone.jpg")
        resolver.set(.missing, for: entry.source.identifier)

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()

        XCTAssertNil(try queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(progress.total, 0)
        XCTAssertEqual(progress.sourceMissing, 0)
        XCTAssertEqual(progress.backedUp, 0)
        XCTAssertEqual(progress.needsAttention, 0)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 1)

        // A second pass has no row to resurrect or re-resolve.
        _ = await runner.runUntilDrained()
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 1)
        XCTAssertNil(try queueStore.entry(for: entry.source, revision: entry.revision))
    }

    func testPhotoLibraryDeletionCancelsInFlightUploadAndDoesNotRecreateQueueRow() async throws {
        let source = UploadSourceIdentity(
            kind: .photoLibraryAsset,
            identifier: "deleted-during-upload",
            resource: .primary
        )
        let entry = UploadBackupSyncQueueEntry(
            source: source,
            revision: UploadBackupRevision(date: resolver.defaultModified),
            originalFilename: "deleted.heic",
            byteCount: 4,
            updatedAt: clock.now
        )
        XCTAssertTrue(queueStore.upsert(entry))

        let stalledUploader = NonCooperativeBackupUploader()
        let runner = BackupSyncRunner(
            queue: queueStore,
            preflight: preflight,
            resolver: resolver,
            identityResolver: makePipeline(),
            uploader: stalledUploader,
            configuration: .init(uploadStallTimeout: 60, uploadStallPollInterval: 5),
            clock: BackupContinuousClock(),
            now: { [clock] in clock!.now }
        )
        let drain = Task { await runner.runUntilDrained() }
        await stalledUploader.uploadStarted.wait()

        let removal = Task { await runner.removeSources(kind: .photoLibraryAsset, identifiers: [source.identifier]) }
        await stalledUploader.cancelStarted.wait()

        XCTAssertNil(
            try queueStore.entry(for: source, revision: entry.revision),
            "local deletion must become authoritative before native cancellation returns")
        let progressWhileNativeCancellationIsPending = await runner.currentProgress()
        XCTAssertEqual(progressWhileNativeCancellationIsPending.total, 0)

        await stalledUploader.cancelRelease.signal()
        await stalledUploader.uploadRelease.signal()
        let removed = await removal.value
        XCTAssertEqual(removed, 1)
        let progress = await drain.value

        XCTAssertEqual(stalledUploader.cancellations, 1)
        XCTAssertNil(try queueStore.entry(for: source, revision: entry.revision))
        XCTAssertEqual(progress.total, 0)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(progress.sourceMissing, 0)
    }

    // MARK: - A removal during the settlement of a finished upload (#756)

    /// Removes `source` through the runner and holds the calling settlement until the removal returns. The settlement
    /// runs off the runner actor, so the removal lands after the runner's removed-source check.
    private static func removeWhileSettling(_ source: UploadSourceIdentity, from runner: BackupSyncRunner) {
        let removed = DispatchSemaphore(value: 0)
        Task {
            _ = await runner.removeSources(kind: source.kind, identifiers: [source.identifier])
            removed.signal()
        }
        removed.wait()
    }

    func testARemovalDuringTheSettlementOfAFinishedUploadEndsOnlyThatPhoto() async throws {
        let removed = seedEntry("removed-while-settling.jpg", ageSeconds: 120)
        let next = seedEntry("next.jpg")
        let queue = SpyQueueStore(inner: queueStore, log: BackupEventLog())
        let events = SpyBackupItemEvents(queue: queueStore)
        let runner = makeRunner(queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1), events: events)
        queue.beforeReconciliationMark = { [runner] reconciliation in
            if reconciliation.source == removed.source { Self.removeWhileSettling(removed.source, from: runner) }
            return true
        }

        let progress = await runner.runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["removed-while-settling.jpg", "next.jpg"])
        XCTAssertEqual(state(of: next), .completed, "the removal of one photo must not end the pass")
        XCTAssertNil(try queueStore.entry(for: removed.source, revision: removed.revision))
        XCTAssertEqual(progress.failed, 0)
        // The photo is on Proton. Its handoff stays: for an exclusion it schedules that photo for the Proton trash.
        XCTAssertTrue(
            events.events.contains {
                guard case .handoff(let id, _, .uploaded, _) = $0 else { return false }
                return id == removed.source.identifier
            })
    }

    func testARemovalDuringTheSettlementOfALivePhotoVideoEndsOnlyThatPhoto() async throws {
        let removed = seedEntry("removed-live.heic", ageSeconds: 120)
        resolver.setSecondaries(["removed-live.mov"], for: removed.source.identifier)
        let next = seedEntry("next.jpg")
        let queue = SpyQueueStore(inner: queueStore, log: BackupEventLog())
        let runner = makeRunner(queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1))
        queue.beforeReconciliationMark = { [runner] reconciliation in
            if reconciliation.source.identifier == removed.source.identifier,
                reconciliation.source.resource != .primary
            {
                Self.removeWhileSettling(removed.source, from: runner)
            }
            return true
        }

        let progress = await runner.runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["removed-live.heic", "removed-live.mov", "next.jpg"])
        XCTAssertEqual(state(of: next), .completed, "the removal of one Live Photo must not end the pass")
        XCTAssertNil(try queueStore.entry(for: removed.source, revision: removed.revision))
        XCTAssertEqual(progress.failed, 0)
    }

    func testAFailedReceiptWriteForAPhotoThatIsStillQueuedEndsThePass() async throws {
        let failing = seedEntry("receipt-write-fails.jpg", ageSeconds: 120)
        let next = seedEntry("next.jpg")
        let queue = SpyQueueStore(inner: queueStore, log: BackupEventLog())
        let runner = makeRunner(queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1))
        // Only the first write fails, so a runner that kept the pass running finishes instead of retrying forever.
        queue.beforeReconciliationMark = { [weak queue] reconciliation in
            guard reconciliation.source == failing.source else { return true }
            queue?.beforeReconciliationMark = nil
            return false
        }

        _ = await runner.runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["receipt-write-fails.jpg"], "a failed local store ends the pass")
        XCTAssertNotNil(try queueStore.entry(for: failing.source, revision: failing.revision))
        XCTAssertEqual(state(of: next), .discovered)
    }

    func testAFailedHandoffWriteEndsThePassEvenWhenTheSourceWasRemoved() async throws {
        let removed = seedEntry("handoff-write-fails.jpg", ageSeconds: 120)
        let next = seedEntry("next.jpg")
        let events = SpyBackupItemEvents(queue: queueStore)
        events.handoffOutcome = .failed
        let runner = makeRunner(throttle: BackupThrottlePolicy(baseConcurrency: 1), events: events)
        // Only the removed photo's handoff fails, so a runner that kept the pass running finishes the next photo.
        events.beforeHandoff = { [runner, weak events] source in
            if source == removed.source {
                Self.removeWhileSettling(removed.source, from: runner)
            } else {
                events?.handoffOutcome = .recorded
            }
        }

        _ = await runner.runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["handoff-write-fails.jpg"], "a failed local store ends the pass")
        XCTAssertNil(try queueStore.entry(for: removed.source, revision: removed.revision))
        XCTAssertEqual(state(of: next), .discovered)
    }

    /// Every state change is written before the runner reports it. A refused write ends the pass, and no progress report
    /// counts the state that the queue does not hold.
    func testARefusedStateWriteEndsThePassAndIsNeverReported() async throws {
        let failing = seedEntry("state-write-fails.jpg", ageSeconds: 120)
        let next = seedEntry("next.jpg")
        let queue = SpyQueueStore(inner: queueStore, log: BackupEventLog())
        let runner = makeRunner(queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1))
        let recorder = BackupProgressRecorder()
        await runner.setOnProgress { recorder.append($0) }
        // Only the first write to uploading fails, so a runner that kept the pass running uploads the next photo.
        queue.beforeStateWrite = { [weak queue] source, state in
            guard source == failing.source, state == .uploading else { return true }
            queue?.beforeStateWrite = nil
            return false
        }

        _ = await runner.runUntilDrained()

        XCTAssertTrue(uploader.requests.isEmpty, "a refused state write ends the pass")
        XCTAssertEqual(state(of: next), .discovered)
        XCTAssertNotEqual(state(of: failing), .uploading, "the refused write changed nothing")
        XCTAssertFalse(recorder.snapshots.contains { $0.uploading > 0 }, "no report counts the refused state")
    }

    // MARK: - A pending row that this build cannot read (#982)

    /// A photo was claimed, and a newer build then wrote its pending row with a value that this build does not know
    /// while the photo was read. The check before the transfer lets it wait without an attempt; its rows, including a
    /// parked receipt of an earlier upload, stay; the next photo backs up.
    func testAQueuedPhotoWithAnUnreadablePendingRowWaitsAndKeepsItsRows() async throws {
        let pendingURL = tempDir.appendingPathComponent("pending-982.sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let parked = seedEntry("waiting.jpg", ageSeconds: 300)
        let receipt = UploadRemoteCommitReconciliation(
            source: parked.source,
            identity: UploadIdentity(
                correctedName: "waiting.jpg", nameHash: "nh", sha1Hex: String(repeating: "0", count: 40),
                sha1Digest: Data(repeating: 0, count: 20), contentHash: "ch"),
            receipt: UploadRemoteCommitReceipt(remoteVolumeID: "vol", remoteLinkID: "earlier-upload"))
        XCTAssertTrue(
            queueStore.markNeedsRemoteReconciliation(
                source: parked.source, revision: parked.revision, reconciliation: receipt, lastError: nil,
                updatedAt: clock.now.addingTimeInterval(-300)))
        let parkedBefore = try XCTUnwrap(queueStore.entry(for: parked.source, revision: parked.revision))
        let waiting = seedEntry("waiting.jpg", ageSeconds: 120, revisionOffset: 1)
        let next = seedEntry("next.jpg")
        let key = PendingSourceKey(waiting.source)
        XCTAssertNotNil(
            pending.exclude([PendingExclusionRequest(key: key, presentation: nil, remote: nil)], at: clock.now))
        XCTAssertNotNil(pending.include([key], at: clock.now))
        let resolving = SourceRemovedDuringResolveResolver(inner: resolver)
        let url = pendingURL
        resolving.onResolve = { entry in
            guard entry.source == waiting.source else { return }
            do { try Self.markWrittenByANewerBuild(url) } catch { XCTFail("\(error)") }
        }
        let recorder = PendingBackupEventRecorder(store: pending)
        let runner = makeRunner(
            resolver: resolving, throttle: BackupThrottlePolicy(baseConcurrency: 1), events: recorder)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        recorder.finish()

        XCTAssertEqual(uploader.requests.map(\.name), ["next.jpg"], "only the photo with a readable row uploads")
        XCTAssertEqual(state(of: next), .completed)
        let kept = try XCTUnwrap(queueStore.entry(for: waiting.source, revision: waiting.revision), "the row stays")
        XCTAssertFalse(kept.state.isTerminalSuccess)
        XCTAssertEqual(kept.attempts, waiting.attempts, "waiting spends no attempt")
        XCTAssertGreaterThan(kept.updatedAt, clock.now, "the photo waits")
        XCTAssertEqual(
            try queueStore.entry(for: parked.source, revision: parked.revision)?.remoteCommitReconciliation,
            parkedBefore.remoteCommitReconciliation, "the parked receipt stays")
    }

    /// A drain that waits for scheduled retries ends while a photo waits for its unreadable pending row; it does not
    /// check that photo again and again within the drain (#982).
    func testADrainThatWaitsForRetriesEndsWhileAPhotoWaitsForItsUnreadableRow() async throws {
        let pendingURL = tempDir.appendingPathComponent("pending-982-drain.sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let waiting = seedEntry("waiting.jpg")
        let key = PendingSourceKey(waiting.source)
        XCTAssertNotNil(
            pending.exclude([PendingExclusionRequest(key: key, presentation: nil, remote: nil)], at: clock.now))
        XCTAssertNotNil(pending.include([key], at: clock.now))
        try Self.markWrittenByANewerBuild(pendingURL)
        let recorder = PendingBackupEventRecorder(store: pending)
        let runner = makeRunner(events: recorder)

        let finished = expectation(description: "the drain ends")
        let drain = Task {
            _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)
        await runner.stop()  // Ends a drain that never ends on its own after the failed wait.
        _ = await drain.value
        recorder.finish()

        XCTAssertTrue(uploader.requests.isEmpty)
        let kept = try XCTUnwrap(queueStore.entry(for: waiting.source, revision: waiting.revision))
        XCTAssertEqual(kept.attempts, waiting.attempts, "waiting spends no attempt")
        XCTAssertGreaterThan(kept.updatedAt, clock.now, "the photo waits")
    }

    /// A photo whose pending row this build cannot read waits at its claim, before its file is exported or hashed,
    /// without an attempt. Once the row reads again, the next claim uploads it (#982).
    func testAPhotoWithAnUnreadablePendingRowWaitsBeforeItsFileIsReadAndUploadsOnceTheRowReads() async throws {
        let pendingURL = tempDir.appendingPathComponent("pending-982-claim.sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let waiting = seedEntry("waiting.jpg")
        try makePendingRowUnreadable(waiting.source, in: pending, at: pendingURL)
        let recorder = PendingBackupEventRecorder(store: pending)

        _ = await makeRunner(events: recorder).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(resolver.resolveCount(for: waiting.source.identifier), 0, "no export")
        XCTAssertEqual(hasher.hashCount, 0, "no hash")
        XCTAssertFalse(
            checker.findBatches.joined().contains(expectedHashes(id: "waiting.jpg").nameHash),
            "its name does not go to Proton")
        XCTAssertTrue(uploader.requests.isEmpty)
        let kept = try XCTUnwrap(queueStore.entry(for: waiting.source, revision: waiting.revision))
        XCTAssertEqual(kept.state, .discovered, "the claim is released")
        XCTAssertEqual(kept.attempts, waiting.attempts, "waiting spends no attempt")
        XCTAssertGreaterThan(kept.updatedAt, clock.now, "the photo waits")

        try withSQLiteDatabase(at: pendingURL) {
            XCTAssertEqual(sqlite3_exec($0, "UPDATE source_state SET desired='included';", nil, nil, nil), SQLITE_OK)
        }
        clock.advance(by: kept.updatedAt.timeIntervalSince(clock.now) + 1)
        _ = await makeRunner(events: recorder).runUntilDrained(mode: .eligibleOnly)
        recorder.finish()

        XCTAssertEqual(uploader.requests.map(\.name), ["waiting.jpg"], "the next claim uploads the photo")
        XCTAssertEqual(state(of: waiting), .completed)
    }

    /// Proton already holds a copy of a photo whose pending row this build cannot read. The photo waits; nothing
    /// adopts the copy, and the pending store stays unchanged byte for byte (#982).
    func testARemoteCopyNeverChangesAnUnreadablePendingRow() async throws {
        let pendingURL = tempDir.appendingPathComponent("pending-982-proof.sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let waiting = seedEntry("waiting.jpg")
        let hashes = expectedHashes(id: "waiting.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .active, linkID: "remote-1")
        ]
        try makePendingRowUnreadable(waiting.source, in: pending, at: pendingURL)
        let before = try StorageFaultState(tablesOf: pendingURL).tables
        XCTAssertFalse(
            before["\(pendingURL.lastPathComponent)/source_state"]?.isEmpty ?? true, "the dump reads the store")
        let recorder = PendingBackupEventRecorder(store: pending)

        _ = await makeRunner(events: recorder).runUntilDrained(mode: .eligibleOnly)
        recorder.finish()

        XCTAssertEqual(try StorageFaultState(tablesOf: pendingURL).tables, before, "the pending store stays unchanged")
        XCTAssertNotEqual(state(of: waiting), .alreadyBackedUp)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    /// A photo that the person dismissed after Photos reported it missing keeps its check while its pending row cannot
    /// be read; its file is not exported (#982).
    func testADismissedPhotoWithAnUnreadablePendingRowKeepsItsCheckWithoutAnExport() async throws {
        let pendingURL = tempDir.appendingPathComponent("pending-982-recheck.sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let entry = seedLibraryEntry("IMG_1.HEIC")
        let reason = BackupIssueRecord(kind: .sourceMissing, detail: "backup.issue_source_missing").persistedValue
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0, lastError: reason,
                updatedAt: clock.now.addingTimeInterval(-60)))
        try makePendingRowUnreadable(entry.source, in: pending, at: pendingURL)
        let recorder = PendingBackupEventRecorder(store: pending)

        _ = await makeRunner(events: recorder).runUntilDrained(mode: .eligibleOnly)
        recorder.finish()

        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 0, "no export")
        let kept = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertTrue(kept.isDismissedSourceRecheck, "the dismissed photo keeps its check")
        XCTAssertEqual(BackupIssueRecord.decode(kept.lastError)?.kind, .sourceMissing)
        XCTAssertGreaterThan(kept.updatedAt, clock.now, "the check waits")
    }

    /// A drain that waits for scheduled retries ends while a dismissed photo waits for its unreadable pending row; it
    /// does not check that photo again and again (#982).
    func testADrainThatWaitsForRetriesEndsWhileADismissedPhotoWaitsForItsUnreadableRow() async throws {
        let pendingURL = tempDir.appendingPathComponent("pending-982-recheck-drain.sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let entry = seedLibraryEntry("IMG_1.HEIC")
        let reason = BackupIssueRecord(kind: .sourceMissing, detail: "backup.issue_source_missing").persistedValue
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0, lastError: reason,
                updatedAt: clock.now.addingTimeInterval(-60)))
        try makePendingRowUnreadable(entry.source, in: pending, at: pendingURL)
        let recorder = PendingBackupEventRecorder(store: pending)
        let runner = makeRunner(events: recorder)

        let finished = expectation(description: "the drain ends")
        let drain = Task {
            _ = await runner.runUntilDrained(mode: .waitForScheduledRetries)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)
        await runner.stop()  // Ends a drain that never ends on its own after the failed wait.
        _ = await drain.value
        recorder.finish()

        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 0, "no export")
        let kept = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertTrue(kept.isDismissedSourceRecheck, "the dismissed photo keeps its check")
    }

    /// Every revision of a photo whose pending row cannot be read waits without a problem; none of them shows under
    /// Needs attention (#982).
    func testEveryRevisionOfAPhotoWithAnUnreadableRowWaitsWithoutAProblem() async throws {
        let pendingURL = tempDir.appendingPathComponent("pending-982-revisions.sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let first = seedEntry("waiting.jpg", ageSeconds: 120)
        let second = seedEntry("waiting.jpg", ageSeconds: 60, revisionOffset: 1)
        try makePendingRowUnreadable(first.source, in: pending, at: pendingURL)
        let recorder = PendingBackupEventRecorder(store: pending)

        // Two photo slots let one claim return both revisions; the second then follows the first in the same worker.
        _ = await makeRunner(events: recorder).runUntilDrained(mode: .eligibleOnly)
        recorder.finish()

        XCTAssertEqual(resolver.resolveCount(for: first.source.identifier), 0, "no export")
        for entry in [first, second] {
            let kept = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(kept.state, .discovered)
            XCTAssertEqual(kept.attempts, entry.attempts)
            XCTAssertNil(BackupIssueRecord.decode(kept.lastError), "waiting is no problem")
        }
        var problems = 0
        try queueStore.decisionForEachProblemEntry { _ in
            problems += 1
            return true
        }
        XCTAssertEqual(problems, 0, "nothing under Needs attention")
    }

    /// A photo whose pending row becomes unreadable while it is read, and whose copy Proton already holds, waits
    /// without an attempt: the store refuses its upload record and stays unchanged (#982).
    func testARefusedRecordOfAPhotoWithAnUnreadableRowSpendsNoAttempt() async throws {
        let pendingURL = tempDir.appendingPathComponent("pending-982-refused.sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let waiting = seedEntry("waiting.jpg")
        let hashes = expectedHashes(id: "waiting.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .active, linkID: "remote-1")
        ]
        let key = PendingSourceKey(waiting.source)
        XCTAssertNotNil(
            pending.exclude([PendingExclusionRequest(key: key, presentation: nil, remote: nil)], at: clock.now))
        XCTAssertNotNil(pending.include([key], at: clock.now))
        let resolving = SourceRemovedDuringResolveResolver(inner: resolver)
        let url = pendingURL
        resolving.onResolve = { _ in
            do { try Self.markWrittenByANewerBuild(url) } catch { XCTFail("\(error)") }
        }
        let recorder = PendingBackupEventRecorder(store: pending)

        _ = await makeRunner(resolver: resolving, events: recorder).runUntilDrained(mode: .eligibleOnly)
        recorder.finish()
        let rows = try StorageFaultState(tablesOf: pendingURL).tables

        let kept = try XCTUnwrap(queueStore.entry(for: waiting.source, revision: waiting.revision))
        XCTAssertEqual(kept.attempts, waiting.attempts, "waiting spends no attempt")
        XCTAssertNotEqual(kept.state, .alreadyBackedUp)
        XCTAssertGreaterThan(kept.updatedAt, clock.now, "the photo waits")
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertNotNil(rows["\(pendingURL.lastPathComponent)/handoff"], "the dump reads the handoff table")
        XCTAssertEqual(rows["\(pendingURL.lastPathComponent)/handoff"] ?? [], [], "no upload record")
    }

    /// A photo with a saved upload receipt whose pending row cannot be read keeps its receipt and is not exported
    /// again (#982).
    func testASavedReceiptOfAPhotoWithAnUnreadableRowStaysWithoutAnExport() async throws {
        let (parked, receipt) = try await runSavedReceiptOfAnUnreadableRow("waiting.jpg", shownReason: nil)

        XCTAssertEqual(resolver.resolveCount(for: parked.source.identifier), 0, "no export")
        let kept = try XCTUnwrap(queueStore.entry(for: parked.source, revision: parked.revision))
        XCTAssertEqual(kept.remoteCommitReconciliation, receipt, "the receipt stays")
        XCTAssertEqual(kept.attempts, parked.attempts, "waiting spends no attempt")
        XCTAssertGreaterThan(kept.updatedAt, clock.now, "the photo waits")
    }

    /// A photo with a saved receipt that waits for its unreadable row keeps the reason it already shows.
    func testASavedReceiptOfAPhotoWithAnUnreadableRowKeepsItsShownReason() async throws {
        let shown = BackupIssueRecord(kind: .unknown, detail: "The earlier reason").persistedValue
        let (parked, receipt) = try await runSavedReceiptOfAnUnreadableRow("waiting-reason.jpg", shownReason: shown)

        let kept = try XCTUnwrap(queueStore.entry(for: parked.source, revision: parked.revision))
        XCTAssertEqual(kept.remoteCommitReconciliation, receipt, "the receipt stays")
        XCTAssertEqual(BackupIssueRecord.decode(kept.lastError)?.detail, "The earlier reason")
    }

    /// Saves an upload receipt for a new photo, makes its pending row unreadable, and runs one eligible pass.
    private func runSavedReceiptOfAnUnreadableRow(
        _ name: String, shownReason: String?
    ) async throws -> (parked: UploadBackupSyncQueueEntry, receipt: UploadRemoteCommitReconciliation) {
        let pendingURL = tempDir.appendingPathComponent("pending-982-\(name).sqlite")
        let pending = try XCTUnwrap(PendingBackupManifestStore(url: pendingURL))
        defer { pending.close() }
        let parked = seedEntry(name, ageSeconds: 300)
        let receipt = UploadRemoteCommitReconciliation(
            source: parked.source,
            identity: UploadIdentity(
                correctedName: name, nameHash: "nh", sha1Hex: String(repeating: "0", count: 40),
                sha1Digest: Data(repeating: 0, count: 20), contentHash: "ch"),
            receipt: UploadRemoteCommitReceipt(remoteVolumeID: "vol", remoteLinkID: "earlier-upload"))
        XCTAssertTrue(
            queueStore.markNeedsRemoteReconciliation(
                source: parked.source, revision: parked.revision, reconciliation: receipt, lastError: shownReason,
                updatedAt: clock.now.addingTimeInterval(-300)))
        try makePendingRowUnreadable(parked.source, in: pending, at: pendingURL)
        let recorder = PendingBackupEventRecorder(store: pending)

        _ = await makeRunner(events: recorder).runUntilDrained(mode: .eligibleOnly)
        recorder.finish()
        return (parked, receipt)
    }

    /// Excludes and includes the source, then writes a `desired` value that this build cannot read.
    private func makePendingRowUnreadable(
        _ source: UploadSourceIdentity, in pending: PendingBackupManifestStore, at url: URL
    ) throws {
        let key = PendingSourceKey(source)
        XCTAssertNotNil(
            pending.exclude([PendingExclusionRequest(key: key, presentation: nil, remote: nil)], at: clock.now))
        XCTAssertNotNil(pending.include([key], at: clock.now))
        try Self.markWrittenByANewerBuild(url)
    }

    /// Writes a desired state that only a newer build knows into every pending source row.
    private static func markWrittenByANewerBuild(_ url: URL) throws {
        try withSQLiteDatabase(at: url) {
            XCTAssertEqual(
                sqlite3_exec($0, "UPDATE source_state SET desired='written-by-a-newer-build';", nil, nil, nil),
                SQLITE_OK)
        }
    }

    func testPhotoDeletedDuringItsIdentityPassReleasesItsTempFiles() async throws {
        let entry = seedEntry("deleted-during-download.heic")
        let removing = SourceRemovedDuringResolveResolver(inner: resolver)
        let runner = makeRunner(resolver: removing)
        removing.onResolve = { entry in
            _ = await runner.removeSources(kind: entry.source.kind, identifiers: [entry.source.identifier])
        }

        _ = await runner.runUntilDrained()

        XCTAssertEqual(removing.cleanupCount, 1, "a staged iCloud original must not outlive a deleted photo")
        XCTAssertNil(try queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testRemovingSourcesKeepsTheIncompleteDuplicateIndexWarning() async throws {
        let source = UploadSourceIdentity(
            kind: .photoLibraryAsset,
            identifier: "removed-while-index-incomplete",
            resource: .primary
        )
        XCTAssertTrue(
            queueStore.upsert(
                UploadBackupSyncQueueEntry(
                    source: source,
                    revision: UploadBackupRevision(date: resolver.defaultModified),
                    originalFilename: "removed.heic",
                    byteCount: 4,
                    updatedAt: clock.now
                )))
        let degraded = UploadRemoteContentIndexHealth.degraded(indexedCount: 989, unresolvedCount: 11)
        checker.contentIndexHealth = degraded
        let stalledUploader = NonCooperativeBackupUploader()
        let runner = makeRunner(uploader: stalledUploader, schedulerClock: BackupContinuousClock())

        let drain = Task { await runner.runUntilDrained() }
        let uploadStarted = await pollUntil { stalledUploader.uploadAttempts == 1 }
        let beforeRemoval = await runner.currentProgress()

        // The removal refreshes the progress from the queue before it waits for native cancellation.
        let removal = Task { await runner.removeSources(kind: .photoLibraryAsset, identifiers: [source.identifier]) }
        let cancelStarted = await pollUntil { stalledUploader.cancellations == 1 }
        let afterRemoval = await runner.currentProgress()

        await stalledUploader.cancelRelease.signal()
        await stalledUploader.uploadRelease.signal()
        _ = await removal.value
        _ = await drain.value

        XCTAssertTrue(uploadStarted)
        XCTAssertTrue(cancelStarted)
        XCTAssertEqual(beforeRemoval.remoteContentIndexHealth, degraded)
        XCTAssertEqual(afterRemoval.total, 0, "the snapshot must come from the refreshed queue")
        XCTAssertEqual(afterRemoval.remoteContentIndexHealth, degraded)
        XCTAssertTrue(afterRemoval.remoteContentIndexHealth.shouldWarn)
    }

    func testFinishedPassKeepsTheIncompleteDuplicateIndexWarning() async throws {
        _ = seedEntry("indexed.heic")
        let degraded = UploadRemoteContentIndexHealth.degraded(indexedCount: 989, unresolvedCount: 11)
        checker.contentIndexHealth = degraded
        let runner = makeRunner()

        let finished = await runner.runUntilDrained()

        XCTAssertFalse(finished.isRunning)
        XCTAssertEqual(finished.remoteContentIndexHealth, degraded)
        XCTAssertTrue(finished.remoteContentIndexHealth.shouldWarn)
        let current = await runner.currentProgress()
        XCTAssertEqual(current.remoteContentIndexHealth, degraded)
    }

    /// A runner whose first pass read a degraded duplicate index. Later passes start from a new snapshot.
    private func runnerThatReportedAnIncompleteIndex(
        throttleInputs: @Sendable @escaping () -> BackupThrottleInputs = { .unconstrained }
    ) async -> BackupSyncRunner {
        _ = seedEntry("indexed.heic")
        checker.contentIndexHealth = Self.incompleteIndex
        let runner = makeRunner(throttleInputs: throttleInputs)
        let first = await runner.runUntilDrained()
        XCTAssertEqual(first.remoteContentIndexHealth, Self.incompleteIndex)
        return runner
    }

    private static let incompleteIndex = UploadRemoteContentIndexHealth.degraded(
        indexedCount: 989, unresolvedCount: 11)

    func testIdlePassKeepsTheIncompleteDuplicateIndexWarning() async throws {
        let runner = await runnerThatReportedAnIncompleteIndex()

        let idle = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertFalse(idle.isRunning)
        XCTAssertEqual(idle.remoteContentIndexHealth, Self.incompleteIndex)
    }

    func testPassPausedByPolicyKeepsTheIncompleteDuplicateIndexWarning() async throws {
        let network = BackupNetworkBox(.unconstrained)
        let runner = await runnerThatReportedAnIncompleteIndex(throttleInputs: { network.current })
        _ = seedEntry("waiting.heic")
        network.set(BackupThrottleInputs(isNetworkAvailable: false))

        let paused = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertTrue(paused.isPausedByPolicy)
        XCTAssertEqual(paused.remoteContentIndexHealth, Self.incompleteIndex)
    }

    func testCancelledIndexPreparationKeepsTheIncompleteDuplicateIndexWarning() async throws {
        let runner = await runnerThatReportedAnIncompleteIndex()
        checker.prepareRemoteIndexError = CancellationError()

        let cancelled = await runner.runUntilDrained()

        XCTAssertEqual(cancelled.remoteContentIndexHealth, Self.incompleteIndex)
    }

    func testIndexPreparationCancellationReachesTheOperationOwnerWithoutAnAttempt() async throws {
        let errors: [any Error] = [
            CancellationError(), URLError(.cancelled), UploadError.cancelled,
            UploadError.transport(code: NSURLErrorCancelled, message: "cancelled"),
        ]
        for error in errors {
            let runner = makeRunner()
            let entry = seedEntry("index-cancel-\(UUID().uuidString).jpg")
            checker.prepareRemoteIndexError = error
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            do {
                try await runner.checkCancellation()
                XCTFail("index preparation cancellation must reach the operation owner: \(error)")
            } catch {
                XCTAssertTrue(UploadError.isCancellation(error))
            }
            XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
            XCTAssertEqual(uploader.requests.count, 0)
        }
    }

    func testFailedIndexPreparationKeepsTheIncompleteDuplicateIndexWarning() async throws {
        let runner = await runnerThatReportedAnIncompleteIndex()
        checker.prepareRemoteIndexError = URLError(.notConnectedToInternet)

        let failed = await runner.runUntilDrained()

        XCTAssertTrue(failed.remoteIndexPreparationFailed)
        XCTAssertEqual(failed.remoteContentIndexHealth, Self.incompleteIndex)
    }

    func testSuccessfulIndexReadWithoutProblemsClearsTheIncompleteDuplicateIndexWarning() async throws {
        let runner = await runnerThatReportedAnIncompleteIndex()
        let complete = UploadRemoteContentIndexHealth.complete(indexedCount: 1000)
        checker.contentIndexHealth = complete

        let next = await runner.runUntilDrained()

        XCTAssertEqual(next.remoteContentIndexHealth, complete)
        XCTAssertFalse(next.remoteContentIndexHealth.shouldWarn)
        let current = await runner.currentProgress()
        XCTAssertEqual(current.remoteContentIndexHealth, complete)
    }

    /// An identity resolver that answers each named file with its scripted decision.
    private func decided(_ decisions: [String: UploadDuplicateDecision]) -> FakeIdentityResolver {
        let fake = FakeIdentityResolver()
        fake.decisionsByFilename = decisions
        return fake
    }

    /// The issue that a failed row stores: the kind and the text that the person reads.
    private func storedIssue(of entry: UploadBackupSyncQueueEntry) throws -> BackupIssueRecord {
        try XCTUnwrap(
            BackupIssueRecord.decode(try queueStore.entry(for: entry.source, revision: entry.revision)?.lastError))
    }

    /// A decision that the app cannot use parks the row with the fixed text of its internal failure (#1159). An active
    /// row without a link can never clear by waiting, so it parks in a library pass too (#1627).
    func testADecisionThatTheAppCannotUseParksTheRowWithTheTextOfItsInternalFailure() async throws {
        let inconsistent = seedEntry("inconsistent.jpg")
        let inconsistentRunner = makeRunner(
            identityResolver: decided(["inconsistent.jpg": .skip(.inconsistentRemoteState, remoteLinkID: nil)]))
        _ = await inconsistentRunner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(
            try queueStore.entry(for: inconsistent.source, revision: inconsistent.revision)?.attempts, 1,
            "a library pass spends an attempt on it")
        _ = await inconsistentRunner.runUntilDrained()
        let inconsistentIssue = try storedIssue(of: inconsistent)
        XCTAssertEqual(inconsistentIssue.kind, .remoteService)
        XCTAssertEqual(inconsistentIssue.detail, L10n.string("upload.error_remote_inconsistent"))
        XCTAssertEqual(state(of: inconsistent), .failed)

        // A duplicate without a link cannot pair its secondaries with a primary.
        let unpaired = seedEntry("unpaired.jpg")
        resolver.setSecondaries(["unpaired.mov"], for: unpaired.source.identifier)
        _ = await makeRunner(
            identityResolver: decided(["unpaired.jpg": .skip(.activeDuplicate, remoteLinkID: nil)])
        ).runUntilDrained()
        let unpairedIssue = try storedIssue(of: unpaired)
        XCTAssertEqual(unpairedIssue.kind, .remoteService)
        XCTAssertEqual(unpairedIssue.detail, L10n.string("upload.error_remote_inconsistent"))
        XCTAssertEqual(state(of: unpaired), .failed, "a main photo without a remote reference parks")
    }

    /// A runner without the deletion journal, as in an album sync, cannot run the deletion check. A photo that waits
    /// for the person's deletion choice ends at once with that reason, without an attempt or a retry (#1734).
    func testAPhotoThatWaitsForTheDeletionChoiceEndsAtOnceInARunnerWithoutTheJournal() async throws {
        let waiting = seedEntry("waiting.jpg")
        let identity = decided(["waiting.jpg": .awaitDeletionCheck])
        _ = await makeRunner(identityResolver: identity).runUntilDrained()

        XCTAssertEqual(state(of: waiting), .failedPermanent)
        XCTAssertEqual(try queueStore.entry(for: waiting.source, revision: waiting.revision)?.attempts, 0)
        let issue = try storedIssue(of: waiting)
        XCTAssertEqual(issue.kind, .deletedElsewhere)
        XCTAssertEqual(issue.detail, L10n.string("backup.issue_deleted_elsewhere"))
        XCTAssertEqual(resolver.resolveCount(for: waiting.source.identifier), 1, "no retry")
    }

    /// A paired video whose copy states no role under its main photo is not final for this photo: in a one-shot drain
    /// it takes its finite attempts and parks, so the drain ends (#1627).
    func testASecondaryWhoseCopyIsNotFinalYetParksInAOneShotDrainWithTheLocalizedText() async throws {
        let entry = seedLivePhotoWhoseVideoCopyIsNotFinal()

        _ = await makeRunner().runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic"])
        let issue = try storedIssue(of: entry)
        XCTAssertEqual(issue.kind, .remoteService)
        XCTAssertEqual(issue.detail, L10n.string("upload.error_remote_copy_not_final"))
        XCTAssertEqual(state(of: entry), .failed)
    }

    /// In a library pass the same paired video waits without an attempt (#1627).
    func testASecondaryWhoseCopyIsNotFinalYetWaitsInALibraryPass() async throws {
        let entry = seedLivePhotoWhoseVideoCopyIsNotFinal()

        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic"], "the video never uploads a second copy")
        let issue = try storedIssue(of: entry)
        XCTAssertEqual(issue.detail, L10n.string("upload.error_remote_copy_not_final"))
        XCTAssertEqual(issue.remoteCopyWait?.waits, 1)
        XCTAssertEqual(state(of: entry), .discovered)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
    }

    /// A Live Photo whose video has a copy without LinkState, and whose state read answers without a State.
    private func seedLivePhotoWhoseVideoCopyIsNotFinal() -> UploadBackupSyncQueueEntry {
        let entry = seedEntry("live.heic")
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        checker.remoteItemsByNameHash["nh(live.mov)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(live.mov)", contentHash: expectedContentHash(path: "/backup/live.heic#live.mov"),
                linkState: nil, linkID: "paired")
        ]
        checker.linkVisibilityByID["paired"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: false, hasExplicitPhotoState: false)
        return entry
    }

    /// A paired video whose omitted row is an active copy under another main photo uploads under its own main photo,
    /// as the same answer with an explicit LinkState does; the Live Photo completes (#1627).
    func testASecondaryWhoseCopyIsUnderAnotherMainPhotoUploadsUnderItsOwnMainPhoto() async throws {
        let entry = seedLivePhotoWhoseVideoCopyIsNotFinal()
        checker.linkVisibilityByID["paired"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "another-main", hasExplicitState: true, hasExplicitPhotoState: true)

        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic", "live.mov"])
        XCTAssertEqual(state(of: entry), .completed)
    }

    /// Another error between two checks (a lost connection, a temporary Proton failure, an original that Photos cannot
    /// hand out yet) keeps the start and the count of the wait for a copy that is not final yet (#1627).
    func testAnErrorBetweenTwoChecksKeepsTheWaitOfACopyThatIsNotFinalYet() async throws {
        let entry = seedEntry("incomplete.jpg")
        let fake = FakeIdentityResolver()
        let runner = makeRunner(identityResolver: fake)
        let started = clock.now
        let notFinal = UploadError.internalFailure(.remoteCopyNotFinal)
        let between: [any Error] = [
            URLError(.timedOut), UploadError.retryableBackend(code: 503, message: "busy"),
            UploadError.sourceUnavailable("incomplete.jpg"),
        ]
        var waits = 0
        for interleaved in between {
            fake.errorsByFilename["incomplete.jpg"] = notFinal
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            waits += 1
            let waiting = try storedIssue(of: entry)
            XCTAssertEqual(waiting.remoteCopyWait, .init(since: started, waits: waits), "\(interleaved)")
            clock.advance(by: try XCTUnwrap(waiting.nextAttemptAt).timeIntervalSince(clock.now))

            fake.errorsByFilename["incomplete.jpg"] = interleaved
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            let other = try storedIssue(of: entry)
            XCTAssertNotEqual(other.detail, waiting.detail, "another error stored its own record: \(interleaved)")
            XCTAssertEqual(other.remoteCopyWait, waiting.remoteCopyWait, "the wait rides along: \(interleaved)")
            clock.advance(by: max(0, (other.nextAttemptAt ?? clock.now).timeIntervalSince(clock.now)))
        }
        fake.errorsByFilename["incomplete.jpg"] = notFinal
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let last = try storedIssue(of: entry)
        XCTAssertEqual(last.remoteCopyWait, .init(since: started, waits: 4), "the count continues")
        XCTAssertEqual(last.waitingSince, started, "the start stays")
        XCTAssertEqual(try XCTUnwrap(last.nextAttemptAt).timeIntervalSince(clock.now), 512, "the wait keeps doubling")
    }

    /// The week counts from the first check, also when the record of another error lies between (#1627).
    func testACopyThatIsNotFinalYetParksAfterAWeekAlsoBehindAnotherError() async throws {
        let week = 7 * 24 * 3600.0
        let entry = seedEntry(
            "incomplete.jpg",
            lastError: BackupIssueRecord(
                kind: .network, detail: "The network connection was lost.",
                nextAttemptAt: clock.now.addingTimeInterval(-60), automaticRetryAttempt: 3,
                remoteCopyWait: .init(since: clock.now.addingTimeInterval(-week), waits: 20)
            ).persistedValue)
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["incomplete.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)

        _ = await makeRunner(identityResolver: fake).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: entry), .failed, "a week after the first check the row parks")
    }

    /// A duplicate row whose LinkState the server left out settles as backed up when one state read proves
    /// the remote copy complete - without a second upload (#1609).
    func testAnIncompleteDuplicateStateWithAProvenRemoteCopySettlesAsBackedUpWithoutUpload() async throws {
        let entry = seedEntry("incomplete.jpg")
        let hashes = expectedHashes(id: "incomplete.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: nil,
                linkID: "remote-incomplete")
        ]
        checker.linkVisibilityByID["remote-incomplete"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)

        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: entry), .alreadyBackedUp)
        XCTAssertTrue(uploader.requests.isEmpty, "a proven remote copy must never upload a second time")
        XCTAssertEqual(progress.alreadyBackedUp, 1)
        XCTAssertEqual(progress.backedUp, 1)
    }

    /// A copy at Proton that is not final yet waits in a library pass without an attempt. The wait starts at the retry
    /// cap and doubles up to six hours; it never parks before a week (#1609, #1627).
    func testACopyThatIsNotFinalYetWaitsLongerEachTimeUpToSixHours() async throws {
        let entry = seedEntry("incomplete.jpg")
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["incomplete.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)
        let runner = makeRunner(identityResolver: fake)

        var waits: [TimeInterval] = []
        for pass in 0..<12 {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            let issue = try storedIssue(of: entry)
            XCTAssertEqual(issue.kind, .remoteService, "the row stays in the automatic section")
            XCTAssertEqual(issue.detail, L10n.string("upload.error_remote_copy_not_final"))
            XCTAssertEqual(issue.automaticRetryAttempt, pass + 1)
            XCTAssertEqual(state(of: entry), .discovered, "the wait never becomes a failure within a week")
            XCTAssertEqual(
                try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0,
                "the wait never spends an attempt")
            let next = try XCTUnwrap(issue.nextAttemptAt)
            waits.append(next.timeIntervalSince(clock.now))
            clock.advance(by: next.timeIntervalSince(clock.now))
        }
        XCTAssertEqual(waits, [64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 21600, 21600, 21600])
        XCTAssertEqual(fake.resolved.count, 12, "each pass checks the row once")
    }

    /// The count of waits stops at 32, and the wait at six hours, also for a row that an earlier build counted (#1627).
    func testTheWaitOfACopyThatIsNotFinalYetKeepsItsCapsAtTheLastOrdinal() async throws {
        let detail = L10n.string("upload.error_remote_copy_not_final")
        let entry = seedEntry(
            "incomplete.jpg",
            lastError: BackupIssueRecord(
                kind: .remoteService, detail: detail, nextAttemptAt: clock.now.addingTimeInterval(-60),
                automaticRetryAttempt: 32, waitingSince: clock.now.addingTimeInterval(-3600)
            ).persistedValue)
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["incomplete.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)

        _ = await makeRunner(identityResolver: fake).runUntilDrained(mode: .eligibleOnly)

        let issue = try storedIssue(of: entry)
        XCTAssertEqual(issue.automaticRetryAttempt, 32, "the count stops at 32")
        XCTAssertEqual(try XCTUnwrap(issue.nextAttemptAt).timeIntervalSince(clock.now), 6 * 3600, "at most six hours")
        XCTAssertEqual(issue.waitingSince, clock.now.addingTimeInterval(-3600), "the wait keeps its start")
        XCTAssertEqual(state(of: entry), .discovered)
    }

    /// The jitter spreads the wait over its second half, so rows that started together do not check together (#1627).
    func testTheJitterSpreadsTheWaitOfACopyThatIsNotFinalYet() async throws {
        let entry = seedEntry("incomplete.jpg")
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["incomplete.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)

        _ = await makeRunner(identityResolver: fake, remoteCopyWaitJitter: { 0.5 }).runUntilDrained(mode: .eligibleOnly)

        let issue = try storedIssue(of: entry)
        XCTAssertEqual(try XCTUnwrap(issue.nextAttemptAt).timeIntervalSince(clock.now), 48, "64 s less a quarter")
        XCTAssertEqual(issue.automaticRetryAttempt, 1)
    }

    /// After a week of waiting the row parks with its copy at Proton incomplete (#1627, #1712, #1733): Back Up Now can
    /// still try again.
    func testACopyThatIsNotFinalYetParksForThePersonAfterAWeek() async throws {
        let detail = L10n.string("upload.error_remote_copy_not_final")
        func record(waitingFor age: TimeInterval) -> String {
            BackupIssueRecord(
                kind: .remoteService, detail: detail, nextAttemptAt: clock.now.addingTimeInterval(-60),
                automaticRetryAttempt: 20, waitingSince: clock.now.addingTimeInterval(-age)
            ).persistedValue
        }
        let week = 7 * 24 * 3600.0
        let waiting = seedEntry("almost.jpg", lastError: record(waitingFor: week - 60))
        let parked = seedEntry("week.jpg", lastError: record(waitingFor: week))
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["almost.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)
        fake.errorsByFilename["week.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)

        _ = await makeRunner(identityResolver: fake).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: waiting), .discovered, "less than a week still waits")
        XCTAssertEqual(state(of: parked), .failed, "after a week the row parks")
        let row = try XCTUnwrap(try queueStore.entry(for: parked.source, revision: parked.revision))
        XCTAssertEqual(row.attempts, 1)
        let issue = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
        XCTAssertEqual(issue.detail, detail)
        let outcome = BackupItemOutcome(state: row.state, record: issue, now: clock.now)
        XCTAssertEqual(outcome.category, .userResolvable, "the person can try again")
        XCTAssertTrue(outcome.isRetryable)
        XCTAssertEqual(issue.remoteCopyUnavailable, true, "the week ended")
        XCTAssertEqual(issue.remoteCopyWait?.since, clock.now.addingTimeInterval(-week), "the start of the wait stays")
        XCTAssertEqual(issue.remoteCopyWait?.checkedAt, clock.now, "the time of the check")
        XCTAssertEqual(
            BackupPhotoGroup.of(state: row.state, record: issue, sourceKind: row.source.kind), .incompleteInProton)
    }

    /// #1732: no automatic run checks a copy at Proton that ended its week again, because each check reads the whole
    /// original (an iCloud original downloads again). Back Up Now checks it, parks it again at once without another
    /// week, and the row records the time of that check.
    func testOnlyBackUpNowChecksAnEndedCopyWaitAgain() async throws {
        let week = 7 * 24 * 3600.0
        let started = clock.now.addingTimeInterval(-week)
        let entry = seedEntry(
            "week.jpg",
            lastError: BackupIssueRecord(
                kind: .remoteService, detail: L10n.string("upload.error_remote_copy_not_final"),
                nextAttemptAt: clock.now.addingTimeInterval(-60), automaticRetryAttempt: 20, waitingSince: started,
                remoteCopyWait: .init(since: started, waits: 20)
            ).persistedValue)
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["week.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)
        _ = await makeRunner(identityResolver: fake).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .failed)
        XCTAssertEqual(try storedIssue(of: entry).remoteCopyWait?.checkedAt, clock.now)
        let reads = { fake.resolved.filter { $0 == "week.jpg" }.count }
        XCTAssertEqual(reads(), 1)

        // The next launch and each later automatic run leave the row: no resolver call, so no read of the original.
        clock.advance(by: 3_600)
        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now, attempts: 7), 0)
        _ = await makeRunner(identityResolver: fake).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .failed)
        XCTAssertEqual(reads(), 1, "no automatic read")

        // Back Up Now checks it again.
        clock.advance(by: 3_600)
        XCTAssertGreaterThan(queueStore.makeRetryableWorkEligible(updatedAt: clock.now), 0)
        _ = await makeRunner(identityResolver: fake).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(reads(), 2, "Back Up Now reads it")
        XCTAssertEqual(state(of: entry), .failed, "parked again at once, without another week")
        let issue = try storedIssue(of: entry)
        XCTAssertEqual(issue.remoteCopyWait?.since, started, "the wait keeps its start")
        XCTAssertEqual(issue.remoteCopyWait?.checkedAt, clock.now, "the row records its last check")
        XCTAssertEqual(issue.remoteCopyUnavailable, true)
    }

    /// #1732: a new revision of the photo is a new row, so it is checked again although its older revision ended its
    /// wait.
    func testANewRevisionOfAnEndedCopyWaitIsCheckedAgain() async throws {
        let ended = seedEntry(
            "week.jpg", state: .failed, attempts: 1,
            lastError: BackupIssueRecord(
                kind: .remoteService, detail: L10n.string("upload.error_remote_copy_not_final"),
                remoteCopyWait: .init(since: clock.now.addingTimeInterval(-8 * 24 * 3600), waits: 20),
                remoteCopyUnavailable: true
            ).persistedValue)
        let edited = seedEntry("week.jpg", revisionOffset: 1_000_000)
        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now, attempts: 7), 0)
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["week.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)

        _ = await makeRunner(identityResolver: fake).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(fake.resolved.filter { $0 == "week.jpg" }.count, 1, "only the new revision is read")
        XCTAssertEqual(state(of: ended), .failed)
        XCTAssertEqual(state(of: edited), .discovered, "the new revision starts its own wait")
    }

    /// #1712: another error during the recheck of an unfinished copy keeps the start of its wait, so the next recheck
    /// parks it again at once instead of starting another week.
    func testAnotherErrorDuringTheRecheckKeepsTheStartOfTheWait() async throws {
        // One attempt, so the other error parks at once.
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 1)
        let started = clock.now.addingTimeInterval(-8 * 24 * 3600)
        let entry = seedEntry(
            "week.jpg", state: .failed, attempts: 4,
            lastError: BackupIssueRecord(
                kind: .remoteService, detail: L10n.string("upload.error_remote_copy_not_final"),
                remoteCopyWait: .init(since: started, waits: 20), remoteCopyUnavailable: true
            ).persistedValue)
        let attempts = BackupAutomaticRetryPlanner.automaticRequeueAttempts(retry)
        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now, attempts: attempts), 0, "no automatic check")
        XCTAssertGreaterThan(queueStore.makeRetryableWorkEligible(updatedAt: clock.now), 0, "Back Up Now")
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["week.jpg"] = UploadError.backend("broken read")
        _ = await makeRunner(identityResolver: fake, retry: retry).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .failed)
        XCTAssertEqual(try storedIssue(of: entry).remoteCopyWait?.since, started, "the wait keeps its start")

        clock.advance(by: 3_600)
        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now, attempts: attempts), 1)
        fake.errorsByFilename["week.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)
        _ = await makeRunner(identityResolver: fake, retry: retry).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .failed, "parked again at once")
        let issue = try storedIssue(of: entry)
        XCTAssertEqual(issue.remoteCopyWait?.since, started, "no new week")
        XCTAssertEqual(issue.remoteCopyUnavailable, true)
    }

    /// #1732: every automatic run leaves a row whose copy at Proton ended its week, also the first run of a launch;
    /// the person's Back Up Now checks it again.
    func testAutomaticRunsLeaveAnEndedRemoteCopyWait() throws {
        let ended = seedEntry(
            "ended.jpg", state: .failed, attempts: 4,
            lastError: BackupIssueRecord(
                kind: .remoteService, detail: "not final", remoteCopyWait: .init(since: clock.now, waits: 20),
                remoteCopyUnavailable: true
            ).persistedValue)
        let other = seedEntry(
            "other.jpg", state: .failed, attempts: 4,
            lastError: BackupIssueRecord(kind: .unknown, detail: "x").persistedValue)
        let interruption = try SQLiteReadInterrupt(
            in: queueStore!, matching: "SELECT rowid, last_error FROM backup_sync_queue WHERE state = 'failed'",
            afterRows: 1)
        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now, attempts: 3), 0, "an interrupted read")
        XCTAssertTrue(interruption.fired)
        interruption.stop()
        XCTAssertEqual(state(of: other), .failed)

        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now, attempts: 3), 1, "the first run of a launch")
        XCTAssertEqual(state(of: ended), .failed, "an automatic run leaves it")
        XCTAssertEqual(state(of: other), .discovered)
        XCTAssertGreaterThan(queueStore.makeRetryableWorkEligible(updatedAt: clock.now), 0)
        XCTAssertEqual(state(of: ended), .discovered, "Back Up Now checks it again")
    }

    /// #1715: Back Up Now gives the whole budget also to a failed row that an automatic run already moved with one
    /// attempt left; a draft-blocked row keeps its draft count.
    func testBackUpNowGivesTheWholeBudgetAfterAnAutomaticRun() throws {
        let moved = seedEntry(
            "moved.jpg", state: .failed, attempts: 8,
            lastError: BackupIssueRecord(kind: .unknown, detail: "earlier failure").persistedValue)
        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now, attempts: 7), 1)
        let draft = seedEntry("draft.jpg", state: .blockedByDraft, attempts: 2)
        let interruption = try SQLiteReadInterrupt(in: queueStore!, matching: "AND attempts > 0", afterRows: 1)
        XCTAssertEqual(queueStore.makeRetryableWorkEligible(updatedAt: clock.now), 0, "an interrupted read")
        XCTAssertTrue(interruption.fired)
        interruption.stop()
        XCTAssertEqual(try queueStore.entry(for: moved.source, revision: moved.revision)?.attempts, 7)
        XCTAssertEqual(state(of: draft), .blockedByDraft)

        XCTAssertGreaterThan(queueStore.makeRetryableWorkEligible(updatedAt: clock.now), 0)

        XCTAssertEqual(try queueStore.entry(for: moved.source, revision: moved.revision)?.attempts, 0)
        XCTAssertEqual(try queueStore.entry(for: draft.source, revision: draft.revision)?.attempts, 2)
    }

    /// #1715: a wait that spends no attempt between two draft checks keeps the draft count, so a draft at Proton still
    /// ends as a stale draft after its budget.
    func testANetworkWaitBetweenDraftChecksKeepsTheDraftCount() async throws {
        let entry = seedEntry(
            "draft.jpg", attempts: 1,
            lastError: BackupIssueRecord(
                kind: .network, detail: "offline", nextAttemptAt: clock.now.addingTimeInterval(-60),
                automaticRetryAttempt: 1
            ).persistedValue)
        let hashes = expectedHashes(id: "draft.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(nameHash: hashes.nameHash, contentHash: nil, linkState: .draft, linkID: nil)
        ]

        _ = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: entry), .blockedByDraft)
        XCTAssertEqual(
            try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 2, "the count goes on")
    }

    /// #1715: a failed row that runs again by itself gets one attempt, not a new budget: a row that fails again parks
    /// at once instead of reading its original up to the whole budget again.
    func testAnAutomaticRequeueGivesAFailedRowOneAttempt() async throws {
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 4)
        let entry = seedEntry("stuck.jpg", state: .failed, attempts: 4)
        XCTAssertEqual(
            queueStore.requeueFailed(
                updatedAt: clock.now, attempts: BackupAutomaticRetryPlanner.automaticRequeueAttempts(retry)), 1)
        let fake = FakeIdentityResolver()
        fake.errorsByFilename["stuck.jpg"] = UploadError.internalFailure(.remoteCopyNotFinal)

        _ = await makeRunner(identityResolver: fake, retry: retry).runUntilDrained()

        XCTAssertEqual(state(of: entry), .failed, "the row parks again")
        XCTAssertEqual(fake.resolved.filter { $0 == "stuck.jpg" }.count, 1, "one attempt, not the whole budget")
    }

    /// A one-shot drain (an album or a folder backup) ends while a copy at Proton is not final yet: the row takes its
    /// finite attempts and parks, as before #1609 (#1627).
    func testAOneShotDrainEndsWhileACopyAtProtonIsNotFinalYet() async throws {
        let entry = seedEntry("incomplete.jpg")
        let hashes = expectedHashes(id: "incomplete.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: nil, linkID: "not-final")
        ]
        // The live answer for such a link: it is listed, but without an explicit State.
        checker.linkVisibilityByID["not-final"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: false, hasExplicitPhotoState: false)
        let runner = makeRunner()
        // A drain that never ends would hang the test; the watchdog stops it, and the assertions below then fail.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(60))
            await runner.stop()
        }
        defer { watchdog.cancel() }

        _ = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .failed, "the drain ended with the row parked")
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 4)
        XCTAssertEqual(try storedIssue(of: entry).detail, L10n.string("upload.error_remote_copy_not_final"))
        XCTAssertTrue(uploader.requests.isEmpty, "a copy that is not final never uploads a second time")
    }

    func testAFailedHandoffOfAnExistingPhotoParksTheRowWithTheFixedText() async throws {
        let entry = seedEntry("duplicate.jpg")
        let events = SpyBackupItemEvents(queue: queueStore)
        events.handoffOutcome = .failed

        _ = await makeRunner(
            identityResolver: decided(["duplicate.jpg": .skip(.activeDuplicate, remoteLinkID: "remote-link")]),
            events: events
        ).runUntilDrained()

        XCTAssertNotEqual(state(of: entry), .completed, "the grid needs the handoff before the row settles")
        let issue = try storedIssue(of: entry)
        XCTAssertEqual(issue.kind, .remoteService)
        XCTAssertEqual(issue.detail, "Pending handoff could not be persisted")
    }

    /// A pass over rows that Proton already holds, in a queue that mixes older discovered rows with newer queued
    /// rows. The claim takes the newest rows first, so the look-ahead must warm rows in claim order: a window that
    /// fills with one state first leaves the claimed rows cold, and each cold row costs its own request. A window of
    /// 30 rows and a cadence of 20 starts keep the ratio of the shipped values on a queue of 70 rows.
    func testAMixedQueueOfBackedUpPhotosNeedsFewDuplicateCheckRequests() async throws {
        var entries: [UploadBackupSyncQueueEntry] = []
        for index in 0..<70 {
            let isQueued = index >= 25
            let id = "\(isQueued ? "queued" : "discovered")-\(index).jpg"
            let hashes = expectedHashes(id: id)
            checker.remoteItemsByNameHash[hashes.nameHash] = [
                RemotePhotoDuplicate(
                    nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .active, linkID: "in-\(id)")
            ]
            entries.append(
                seedEntry(id, state: isQueued ? .queuedForUpload : .discovered, revisionOffset: isQueued ? 100_000 : 0))
        }

        _ = await makeRunner(primeLookahead: (window: 30, cadence: 20)).runUntilDrained()

        let unsettled = entries.filter { state(of: $0) != .alreadyBackedUp }
        XCTAssertEqual(unsettled.count, 0, "every backed-up photo settles without an upload")
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertLessThan(checker.findBatches.count * 4, entries.count, "fewer than one request for four photos")
    }

    /// The look-ahead warms the duplicate cache from the rows about to run. A read of those rows that fails warms
    /// nothing, and the per-item check still runs and uploads the photo (#1154).
    func testAFailedLookAheadReadWarmsNothingAndTheItemStillUploads() async throws {
        let entry = seedEntry("ahead.jpg")
        let spy = SpyQueueStore(inner: queueStore, log: BackupEventLog())
        spy.unknownRowReadStates = [.discovered, .queuedForUpload]
        let fake = FakeIdentityResolver()

        _ = await makeRunner(identityResolver: fake, queue: spy).runUntilDrained()

        XCTAssertTrue(fake.primedFilenames.isEmpty, "no row was read, so none is primed")
        XCTAssertEqual(uploader.requests.map(\.name), ["corrected-ahead.jpg"])
        XCTAssertEqual(state(of: entry), .completed)
    }

    /// The window of the look-ahead holds rows that a claim can take. Folder files below a root that another volume
    /// holds are due and newer than the waiting photos, and every claim refuses them: they must not fill the window.
    func testTheLookAheadWindowHoldsNoFileThatTheClaimFilterBlocks() async throws {
        let filter = BackupFileClaimFilter(
            presentRoots: ["/backup/"], readableRoots: ["/backup/"], registeredRoots: nil,
            blockedRoots: ["/Volumes/X/"])
        let base = UploadBackupRevision(date: resolver.defaultModified).rawValue
        for index in 0..<8 {
            XCTAssertTrue(
                queueStore.upsert(
                    UploadBackupSyncQueueEntry(
                        source: .file(URL(fileURLWithPath: "/Volumes/X/blocked-\(index).jpg")),
                        revision: UploadBackupRevision(rawValue: base + 1_000 + Int64(index)),
                        originalFilename: "blocked-\(index).jpg", byteCount: 4, state: .discovered,
                        updatedAt: clock.now.addingTimeInterval(-60))))
        }
        let waiting = (0..<4).map { seedEntry("waiting-\($0).jpg").originalFilename }
        let fake = FakeIdentityResolver()

        let runner = makeRunner(
            identityResolver: fake, resolver: FileFilteringResolver(inner: resolver, filter: filter),
            primeLookahead: (window: 4, cadence: 1_000))
        fake.onPrime = { Task { await runner.stop() } }
        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(Set(fake.primedFilenames.first ?? []), Set(waiting), "the window holds the waiting photos")
    }

    func testALostPathDuringClaimPreparationLeavesTheRowUnclaimed() async {
        let entry = seedEntry("wait-for-next-turn.jpg")
        var initial = BackupThrottleInputs()
        initial.isAppInBackground = true
        let runtime = BackupNetworkBox(initial)
        let reads = ClaimFilterReads()
        let filtered = FileFilteringResolver(inner: resolver) {
            if reads.isAfterLookahead() {
                var yielded = runtime.current
                yielded.isNetworkAvailable = false
                runtime.set(yielded)
            }
            return nil
        }
        let writes = BackupEventLog()
        let queue = SpyQueueStore(inner: queueStore, log: writes)
        let runner = makeRunner(resolver: filtered, queue: queue, throttleInputs: { runtime.current })
        let end = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertTrue(end.isPausedByPolicy)
        XCTAssertNil(writes.firstIndex(of: "queue.claimRunnable"), "the lost path must prevent the claim itself")
        XCTAssertEqual(state(of: entry), .discovered)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    /// A photo that the person dismissed needs a check and no duplicate check. It leaves the look-ahead before the
    /// window is cut, so the newer dismissed photos do not push the waiting photos of another state out of it.
    func testTheLookAheadWindowHoldsNoDismissedPhotoThatNeedsNoWarming() async throws {
        let base = UploadBackupRevision(date: resolver.defaultModified).rawValue
        let missing = BackupIssueRecord(
            kind: .sourceMissing, detail: BackupItemOutcome.sourceUnavailableDetail, automaticRetryAttempt: 1,
            waitingSince: nil)
        for index in 0..<4 {
            XCTAssertTrue(
                queueStore.upsert(
                    UploadBackupSyncQueueEntry(
                        source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "dismissed-\(index)"),
                        revision: UploadBackupRevision(rawValue: base + 1_000 + Int64(index)),
                        originalFilename: "dismissed-\(index).heic", byteCount: 4, state: .discovered,
                        lastError: missing.persistedValue, updatedAt: clock.now.addingTimeInterval(-60))))
        }
        let waiting = (0..<4).map { seedEntry("waiting-\($0).jpg", state: .queuedForUpload).originalFilename }
        let fake = FakeIdentityResolver()

        let runner = makeRunner(identityResolver: fake, primeLookahead: (window: 4, cadence: 1_000))
        // The first warm-up is the one under test; the dismissed photos would keep the pass busy after it.
        fake.onPrime = { Task { await runner.stop() } }
        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(Set(fake.primedFilenames.first ?? []), Set(waiting), "the window holds the waiting photos")
    }

    /// The look-ahead only warms the duplicate cache; it never decides what a claim takes. Newer dismissed photos fill
    /// the window of their state, so it warms none of the waiting photos, and every waiting photo still uploads.
    func testAFullLookAheadWindowOfDismissedPhotosStillLetsEveryWaitingPhotoUpload() async throws {
        let base = UploadBackupRevision(date: resolver.defaultModified).rawValue
        let missing = BackupIssueRecord(
            kind: .sourceMissing, detail: BackupItemOutcome.sourceUnavailableDetail, automaticRetryAttempt: 1,
            waitingSince: nil)
        for index in 0..<4 {
            XCTAssertTrue(
                queueStore.upsert(
                    UploadBackupSyncQueueEntry(
                        source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "dismissed-\(index)"),
                        revision: UploadBackupRevision(rawValue: base + 1_000 + Int64(index)),
                        originalFilename: "dismissed-\(index).heic", byteCount: 4, state: .discovered,
                        lastError: missing.persistedValue, updatedAt: clock.now.addingTimeInterval(-60))))
        }
        let waiting = (0..<4).map { seedEntry("waiting-\($0).jpg") }
        let fake = FakeIdentityResolver()

        _ = await makeRunner(identityResolver: fake, primeLookahead: (window: 4, cadence: 1_000))
            .runUntilDrained(mode: .eligibleOnly)

        XCTAssertTrue(fake.primedFilenames.first?.isEmpty ?? true, "the window held no waiting photo")
        XCTAssertEqual(waiting.map { state(of: $0) }, Array(repeating: .completed, count: 4))
        XCTAssertEqual(Set(uploader.requests.map(\.name)), Set(waiting.map { "corrected-\($0.originalFilename)" }))
    }

    /// A claim leaves out every row of a source that runs now, so the look-ahead does not warm such a row either. The
    /// photo `x` has two revisions; the newer one runs and holds at the uploader while `y` settles and frees a slot.
    /// The look-ahead of that round warms `z` only, and not the older revision of `x`.
    func testTheLookAheadLeavesOutTheRowsOfTheSourceThatRunsNow() async throws {
        _ = seedEntry("x.jpg")
        _ = seedEntry("x.jpg", revisionOffset: 2_000)
        _ = seedEntry("y.jpg", revisionOffset: 1_000)
        _ = seedEntry("z.jpg", revisionOffset: 500)
        let gated = CommitThenGateUploader(gatedName: "corrected-x.jpg")
        let fake = FakeIdentityResolver()
        let secondPrime = BackupUploadTestLatch()
        fake.onPrime = { [fake] in
            if fake.primedFilenames.count == 2 { Task { await secondPrime.signal() } }
        }
        let runner = makeRunner(
            uploader: gated, identityResolver: fake, throttle: BackupThrottlePolicy(baseConcurrency: 2),
            primeLookahead: (window: 10, cadence: 1))

        let drain = Task { await runner.runUntilDrained(mode: .eligibleOnly) }
        await secondPrime.wait()

        XCTAssertEqual(fake.primedFilenames[1], ["z.jpg"], "no row of the running photo is warmed")
        await gated.returnGate.signal()
        _ = await drain.value
    }

    func testDraftBlocksWithBackoffAndNeverCountsAsBackedUp() async throws {
        let entry = seedEntry("draft.jpg")
        let hashes = expectedHashes(id: "draft.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: nil, linkState: .draft, linkID: nil
            )
        ]

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .blockedByDraft)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 1)
        XCTAssertEqual(progress.blocked, 1)
        XCTAssertEqual(progress.backedUp, 0)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertLessThan(progress.fraction, 1.0, "a blocked row must keep the fraction honest")
        let issue = try XCTUnwrap(
            BackupIssueRecord.decode(
                try queueStore.entry(for: entry.source, revision: entry.revision)?.lastError
            ))
        XCTAssertEqual(issue.kind, .remoteDraft)
        XCTAssertNotNil(issue.nextAttemptAt)

        // Next pass after the backoff window: re-checked once more, still blocked, attempts grow.
        clock.advance(by: 120)
        let findsBefore = checker.findCallCount
        _ = await runner.runUntilDrained()
        XCTAssertGreaterThan(checker.findCallCount, findsBefore, "the draft must be re-checked")
        XCTAssertEqual(state(of: entry), .blockedByDraft)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 2)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    /// The scan drain waits for a parked draft's re-check date. It reads the date that the runner's own park write
    /// stored, not a hand-built row.
    func testTheScanDrainWaitsForTheRunnersOwnDraftRecheckDate() async throws {
        let entry = seedEntry("draft.jpg")
        let hashes = expectedHashes(id: "draft.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(nameHash: hashes.nameHash, contentHash: nil, linkState: .draft, linkID: nil)
        ]
        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        let parked = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(parked.state, .blockedByDraft)
        let recheck = try XCTUnwrap(BackupIssueRecord.decode(parked.lastError)?.nextAttemptAt)
        XCTAssertGreaterThan(recheck, clock.now)
        let delay = try XCTUnwrap(PhotoLibraryBackupController.nextDueDelay(in: queueStore, now: clock.now))
        XCTAssertEqual(delay, recheck.timeIntervalSince(clock.now), accuracy: 0.001, "the drain wakes at the re-check")
    }

    func testManualRetryRechecksDraftImmediatelyWithoutBlindUpload() async throws {
        let entry = seedEntry("manual-draft.jpg")
        let hashes = expectedHashes(id: "manual-draft.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash,
                contentHash: nil,
                linkState: .draft,
                linkID: nil
            )
        ]
        let runner = makeRunner()
        _ = await runner.runUntilDrained()
        let first = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(first.state, .blockedByDraft)
        XCTAssertGreaterThan(first.updatedAt, clock.now)

        let findsBefore = checker.findCallCount
        let madeEligible = await runner.makeRetryableWorkEligibleNow()
        XCTAssertEqual(madeEligible, 1)
        let madeDue = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(madeDue.state, .discovered)
        XCTAssertEqual(madeDue.updatedAt, clock.now)
        XCTAssertEqual(madeDue.attempts, 1)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertGreaterThan(checker.findCallCount, findsBefore, "manual retry must bypass the cached draft answer")
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.state, .blockedByDraft)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 2)
        XCTAssertTrue(uploader.requests.isEmpty, "a repeated draft must remain fail-closed")
    }

    /// #1715: a failed row that runs again with one attempt left and then meets a draft waits for the draft with the
    /// whole draft budget; it never ends as a stale draft at once.
    func testAFailedRowThatMeetsADraftGetsTheWholeDraftWait() async throws {
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 4)
        let entry = seedEntry(
            "draft.jpg", state: .failed, attempts: 4,
            lastError: BackupIssueRecord(kind: .unknown, detail: "earlier failure").persistedValue)
        XCTAssertEqual(
            queueStore.requeueFailed(
                updatedAt: clock.now, attempts: BackupAutomaticRetryPlanner.automaticRequeueAttempts(retry)), 1)
        let hashes = expectedHashes(id: "draft.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(nameHash: hashes.nameHash, contentHash: nil, linkState: .draft, linkID: nil)
        ]

        _ = await makeRunner(retry: retry).runUntilDrained()

        XCTAssertEqual(state(of: entry), .blockedByDraft, "the draft wait starts, the row does not end")
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 1)
    }

    func testForeignDraftBecomesDismissiblePermanentFailureAtRetryLimit() async throws {
        let entry = seedEntry("foreign-draft.jpg")
        let hashes = expectedHashes(id: "foreign-draft.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash,
                contentHash: nil,
                linkState: .draft,
                linkID: "foreign-draft",
                clientUID: "another-installation"
            )
        ]
        let runner = makeRunner(retry: BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 2))

        _ = await runner.runUntilDrained()
        XCTAssertEqual(state(of: entry), .blockedByDraft)
        clock.advance(by: 120)
        let progress = await runner.runUntilDrained()

        let parked = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(parked.state, .failedPermanent)
        XCTAssertEqual(parked.attempts, 2)
        XCTAssertEqual(BackupIssueRecord.decode(parked.lastError)?.kind, .remoteDraftStale)
        XCTAssertEqual(progress.failed, 1)
        XCTAssertEqual(progress.blocked, 0)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testOwnInterruptedDraftUploadsThroughExplicitOverride() async throws {
        let entry = seedEntry("own-draft.jpg")
        let hashes = expectedHashes(id: "own-draft.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash,
                contentHash: hashes.contentHash,
                linkState: .draft,
                linkID: "own-draft",
                clientUID: "this-installation"
            )
        ]
        let pipeline = UploadDedupePipeline(
            store: identityStore,
            hasher: hasher,
            checker: checker,
            currentClientUID: "this-installation",
            now: { [clock] in clock!.now }
        )
        let runner = makeRunner(identityResolver: pipeline)

        let progress = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.backedUp, 1)
        XCTAssertEqual(uploader.requests.count, 1)
        XCTAssertTrue(try XCTUnwrap(uploader.requests.first).overrideExistingDraft)
    }

    func testSuccessfulUploadRetiresEveryOlderTerminalFailure() async throws {
        try await assertRunnerRetiresOlderFailures(activeDuplicate: false)
    }

    func testActiveDuplicateRetiresEveryOlderTerminalFailure() async throws {
        try await assertRunnerRetiresOlderFailures(activeDuplicate: true)
    }

    private func assertRunnerRetiresOlderFailures(activeDuplicate: Bool) async throws {
        let current = seedEntry("recovered.jpg")
        let terminalStates: [UploadBackupSyncQueueState] = [
            .sourceMissing, .failedPermanent, .dismissedFailure, .skippedRemoteDeletion,
        ]
        let old = terminalStates.enumerated().map { offset, state in
            seedEntry("recovered.jpg", state: state, revisionOffset: -Int64(offset) - 1)
        }
        var pending = current
        pending.revision = .init(rawValue: current.revision.rawValue - 10)
        pending.state = .failed
        pending.updatedAt = clock.now.addingTimeInterval(900)
        XCTAssertTrue(queueStore.upsert(pending))
        if activeDuplicate {
            let hashes = expectedHashes(id: "recovered.jpg")
            checker.remoteItemsByNameHash[hashes.nameHash] = [
                RemotePhotoDuplicate(
                    nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .active,
                    linkID: "fixture-remote")
            ]
        }

        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: current), activeDuplicate ? .alreadyBackedUp : .completed)
        XCTAssertEqual(uploader.requests.count, activeDuplicate ? 0 : 1)
        for entry in old {
            XCTAssertNil(try queueStore.entry(for: entry.source, revision: entry.revision))
        }
        XCTAssertEqual(try queueStore.entry(for: pending.source, revision: pending.revision), pending)
        XCTAssertEqual(queueStore.count(), 2)
        XCTAssertEqual(queueStore.missingSourceDiscardGeneration(), 0)
    }

    func testActiveDuplicateBecomesAlreadyBackedUpWithoutUpload() async throws {
        let entry = seedEntry("dup.jpg")
        let hashes = expectedHashes(id: "dup.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .active, linkID: "remote-1"
            )
        ]

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .alreadyBackedUp)
        XCTAssertTrue(uploader.requests.isEmpty, "an active duplicate must never re-upload bytes")
        XCTAssertEqual(progress.alreadyBackedUp, 1)
        XCTAssertEqual(progress.backedUp, 1)
        XCTAssertEqual(progress.fraction, 1.0)

        // The preflight index now proves the revision complete - the "backed up" claim is durable.
        let record = stateStore.record(
            for: entry.source,
            revision: UploadBackupRevision(date: resolver.defaultModified)
        )
        XCTAssertEqual(record?.isComplete, true)
    }

    func testActiveDuplicateNeverMaterializesDeferredBytes() async throws {
        let entry = seedEntry("deferred-duplicate.jpg")
        resolver.setDeferredMaterialization(for: entry.source.identifier)
        let hashes = expectedHashes(id: "deferred-duplicate.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash,
                contentHash: hashes.contentHash,
                linkState: .active,
                linkID: "remote-deferred"
            )
        ]

        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: entry), .alreadyBackedUp)
        XCTAssertEqual(
            resolver.materializeCount(for: entry.source.identifier), 0,
            "hash-only PhotoKit probes must not create temp files for known duplicates")
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(progress.backedUp, 1)
    }

    func testNewDeferredResourceMaterializesExactlyOnceBeforeUpload() async throws {
        let entry = seedEntry("deferred-new.jpg")
        resolver.setDeferredMaterialization(for: entry.source.identifier)

        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(resolver.materializeCount(for: entry.source.identifier), 1)
        XCTAssertEqual(uploader.requests.count, 1)
        XCTAssertTrue(uploader.requests[0].fileURL.path.hasSuffix(".materialized"))
        XCTAssertEqual(progress.uploaded, 1)
    }

    func testDeferredResourceChangeIsRehashedBeforeAnyUpload() async throws {
        let entry = seedEntry("deferred-changing.jpg")
        resolver.setDeferredMaterialization(for: entry.source.identifier, mismatchOnce: true)

        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(
            resolver.materializeCount(for: entry.source.identifier), 2,
            "a changed export must be discarded and freshly resolved")
        XCTAssertEqual(uploader.requests.count, 1, "stale hash identity must never reach the uploader")
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1)
    }

    /// A Live Photo video whose late export differs from the checked bytes is never uploaded. The photo waits for the
    /// next pass, like a changed main photo, and the video is exported and checked again.
    func testDeferredSecondaryChangeIsRehashedBeforeItsUpload() async throws {
        let entry = seedEntry("changing-live.heic")
        resolver.setSecondaries(["changing-live.mov"], for: entry.source.identifier)
        resolver.setDeferredSecondary("changing-live.mov", of: entry.source.identifier, mismatchOnce: true)

        _ = await makeRunner().runUntilDrained()

        XCTAssertEqual(
            resolver.materializeCount(for: "\(entry.source.identifier)#changing-live.mov"), 2,
            "a changed export must be discarded and exported again")
        XCTAssertEqual(
            uploader.requests.filter { $0.name == "changing-live.mov" }.count, 1,
            "the changed bytes never reach the uploader")
        // The first pass uploaded the main photo, so the second pass finds it and settles only the video.
        XCTAssertEqual(state(of: entry), .alreadyBackedUp)
    }

    func testTrashIsRespectedAndMissingRemoteStateStaysUnknown() async throws {
        let trashed = seedEntry("trashed.jpg")
        let deleted = seedEntry("deleted.jpg")
        let trashedHashes = expectedHashes(id: "trashed.jpg")
        let deletedHashes = expectedHashes(id: "deleted.jpg")
        checker.remoteItemsByNameHash[trashedHashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: trashedHashes.nameHash, contentHash: trashedHashes.contentHash, linkState: .trashed,
                linkID: "t-1"
            )
        ]
        checker.remoteItemsByNameHash[deletedHashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: deletedHashes.nameHash, contentHash: deletedHashes.contentHash, linkState: nil, linkID: "d-1"
            )
        ]

        let runner = makeRunner()
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: trashed), .skippedRemoteDeletion)
        XCTAssertNotEqual(state(of: deleted), .skippedRemoteDeletion)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(progress.skippedRemoteDeletions, 1)
        XCTAssertEqual(progress.backedUp, 0, "respected deletions must never count as backed up")
        // The complete state read leaves the link out. That proves nothing, so the row waits (#1627).
        XCTAssertEqual(state(of: deleted), .discovered)
        XCTAssertEqual(progress.needsAttention, 0)
        XCTAssertEqual(state(of: trashed)?.isTerminalSuccess, true)
        XCTAssertEqual(state(of: deleted)?.isTerminalSuccess, false)
        XCTAssertEqual(stateStore.count(), 0, "no preflight completeness record may exist for skipped deletions")
    }

    /// The person deleted a backed-up photo in Proton, and the trash was emptied later. Each later check finds no copy:
    /// the photo stays deleted in Proton, uploads nothing, spends no attempt and needs no attention (#984).
    func testAPhotoDeletedInProtonStaysDeletedAfterItsTrashIsEmptied() async throws {
        let entry = seedEntry("emptied.jpg")
        let hashes = expectedHashes(id: "emptied.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .trashed, linkID: "t-1")
        ]
        _ = await makeRunner().runUntilDrained()
        XCTAssertEqual(state(of: entry), .skippedRemoteDeletion)

        checker.remoteItemsByNameHash[hashes.nameHash] = []
        for _ in 0..<3 {
            clock.advance(by: 60)
            let lookups = checker.nameLookupAttemptCount
            _ = seedEntry("emptied.jpg", ageSeconds: 0)  // A rescan checks the photo again.
            let progress = await makeRunner().runUntilDrained()

            XCTAssertGreaterThan(checker.nameLookupAttemptCount, lookups, "the check reads Proton again")
            let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(row.state, .skippedRemoteDeletion)
            XCTAssertEqual(row.attempts, 0)
            XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.kind, .remoteDeletion)
            XCTAssertEqual(progress.skippedRemoteDeletions, 1)
            XCTAssertEqual(progress.needsAttention, 0)
            var problems = 0
            try queueStore.decisionForEachProblemEntry { _ in
                problems += 1
                return true
            }
            XCTAssertEqual(problems, 0, "no failure under Needs attention")
            XCTAssertTrue(uploader.requests.isEmpty)
        }
    }

    /// #1811: Back Up Again reopens a photo whose copy is in the Proton trash, and the next pass ends it the same way.
    /// The choice adds no upload; the photo returns to the list of the group until it is restored in Proton.
    func testAReopenedPhotoWhoseCopyIsStillInTheTrashEndsDeletedInProtonAgain() async throws {
        let entry = seedEntry("trash-reopened.jpg")
        let hashes = expectedHashes(id: "trash-reopened.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .trashed, linkID: "t-1")
        ]
        _ = await makeRunner().runUntilDrained()
        XCTAssertEqual(state(of: entry), .skippedRemoteDeletion)

        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: nil, lastError: nil,
                updatedAt: clock.now))
        _ = await makeRunner().runUntilDrained()

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.state, .skippedRemoteDeletion)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertTrue(uploader.requests.isEmpty)
        let listed = try XCTUnwrap(BackupProblemSnapshot.listed(in: queueStore))
        XCTAssertEqual(listed.rows.compactMap(\.item.source), [entry.source])
    }

    func testUploadRecordsManifestBeforeQueueCompletion() async throws {
        let log = BackupEventLog()
        let spyQueue = SpyQueueStore(inner: queueStore, log: log)
        let spyResolver = SpyIdentityResolver(inner: makePipeline(), log: log)
        _ = seedEntry("fresh.jpg")

        let runner = makeRunner(identityResolver: spyResolver, queue: spyQueue)
        _ = await runner.runUntilDrained()

        let recordIndex = try XCTUnwrap(log.firstIndex(of: "manifest.recordUploaded"))
        let completedIndex = try XCTUnwrap(log.firstIndex(of: "queue.state:completed"))
        XCTAssertLessThan(
            recordIndex, completedIndex,
            "the manifest must remember the upload before the queue row turns terminal")
    }

    func testCrashAfterUploadBeforeRecordResolvesToDuplicateOnRetry() async throws {
        let entry = seedEntry("crash.jpg")
        let hashes = expectedHashes(id: "crash.jpg")
        let crashingUploader = CrashAfterUploadUploader(
            checker: checker,
            contentHashByName: ["crash.jpg": hashes.contentHash]
        )

        let runner = makeRunner(uploader: crashingUploader)
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(crashingUploader.attempts, 1, "the retry must NOT upload the bytes again")
        XCTAssertEqual(state(of: entry), .alreadyBackedUp)
        XCTAssertEqual(progress.backedUp, 1)
        XCTAssertEqual(hasher.hashCount, 1, "the persisted identity must spare the rehash on retry")
    }

    func testOrdinaryRetryPublishesOnceAfterItsWriteAndNeverAfterARefusedWrite() async throws {
        let store = try XCTUnwrap(queueStore)
        for refusesWrite in [false, true] {
            let entry = seedEntry("ordinary-retry-\(refusesWrite).jpg")
            defer { XCTAssertTrue(store.remove(source: entry.source, revision: entry.revision)) }
            resolver.set(.transientFailure(times: 1), for: entry.source.identifier)
            let eligibleAt = clock.now.addingTimeInterval(8)
            let log = BackupEventLog()
            let queue = SpyQueueStore(inner: store, log: log)
            queue.beforeStateWrite = { _, state in !refusesWrite || state != .discovered }
            let runner = makeRunner(
                queue: queue, retry: BackupRetryPolicy(baseDelay: 8, maxDelay: 8, maxAttempts: 3),
                throttle: BackupThrottlePolicy(baseConcurrency: 1))
            await runner.setOnProgress { progress in
                // The transition still names the item. Its separate process-defer publication clears the name.
                guard progress.currentItemName == entry.originalFilename,
                    log.events.contains("queue.state:discovered")
                else { return }
                let persisted = try? store.entry(for: entry.source, revision: entry.revision)
                log.append(
                    "retry-publication:\(persisted?.state.rawValue ?? "unknown"):\(persisted?.updatedAt == eligibleAt):\(progress.waiting):\(progress.checking)"
                )
            }

            _ = await runner.runUntilDrained(mode: .eligibleOnly)

            let row = try XCTUnwrap(store.entry(for: entry.source, revision: entry.revision))
            let publications = log.events.filter { $0.hasPrefix("retry-publication:") }
            XCTAssertEqual(log.events.filter { $0 == "queue.state:discovered" }.count, 1)
            if refusesWrite {
                XCTAssertEqual(row.state, .checking, "the refused retry write changes nothing")
                XCTAssertEqual(row.attempts, 0)
                XCTAssertTrue(publications.isEmpty, "a refused retry write publishes no transition")
            } else {
                XCTAssertEqual(row.state, .discovered)
                XCTAssertEqual(row.attempts, 1, "the ordinary failure spends one attempt with more left")
                XCTAssertEqual(row.updatedAt, eligibleAt)
                XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.nextAttemptAt, eligibleAt)
                XCTAssertEqual(
                    publications, ["retry-publication:discovered:true:1:0"],
                    "the retry publishes exactly once, after its state and date are stored")
            }
        }
    }

    func testTransientFailuresBackOffAndEventuallySucceed() async throws {
        let entry = seedEntry("flaky.jpg")
        resolver.set(.transientFailure(times: 3), for: entry.source.identifier)

        let runner = makeRunner()
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.count, 1)
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 4)
        // Exponential waits for attempts 1..3 must actually be scheduled (no hot loop).
        for expected in [1.0, 2.0, 4.0] {
            XCTAssertTrue(clock.sleeps.contains(expected), "missing backoff wait of \(expected)s in \(clock.sleeps)")
        }
        XCTAssertEqual(progress.uploaded, 1)
    }

    func testRetryBudgetParksAsFailedInsteadOfHotLooping() async throws {
        let entry = seedEntry("broken.jpg")
        resolver.set(.transientFailure(times: 99), for: entry.source.identifier)

        let runner = makeRunner(retry: BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 3))
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .failed)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 3)
        XCTAssertEqual(
            resolver.resolveCount(for: entry.source.identifier), 3, "parked items must stop consuming attempts")
        XCTAssertEqual(progress.failed, 1)
        XCTAssertEqual(progress.needsAttention, 1)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    // MARK: Proton refusals

    private func refusal(of entry: UploadBackupSyncQueueEntry) throws -> BackupIssueRecord? {
        BackupIssueRecord.decode(try queueStore.entry(for: entry.source, revision: entry.revision)?.lastError)
    }

    /// Runs until the photo parks, then lets the app's launch re-queue run `hours` later.
    private func parkAndRelaunch(after hours: Double, retry: BackupRetryPolicy) async {
        _ = await makeRunner(retry: retry).runUntilDrained()
        clock.advance(by: hours * 3600)
        queueStore.requeueFailed(updatedAt: clock.now)
    }

    func testRepeatedProtonRefusalStopsOnlyAfterRoundsThatCoverThreeDays() async throws {
        let entry = seedEntry("refused.jpg")
        uploader.rejectedNames = ["refused.jpg"]
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 2)

        for round in 1...3 {
            await parkAndRelaunch(after: 24, retry: retry)
            XCTAssertEqual(try refusal(of: entry)?.serviceRejection?.rounds, round)
            XCTAssertEqual(state(of: entry), .discovered, "round \(round) keeps the photo in the queue")
        }
        _ = await makeRunner(retry: retry).runUntilDrained()

        XCTAssertEqual(state(of: entry), .failedPermanent, "the fourth daily round covers three days")
        let record = try XCTUnwrap(refusal(of: entry))
        XCTAssertEqual(record.kind, .remoteService)
        XCTAssertEqual(record.serviceRejection?.rounds, 4)
        XCTAssertEqual(record.detail, L10n.string("backup.fail_reason_generic"), "no server text is stored")
        XCTAssertEqual(uploader.requests.count, 8)

        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now), 0, "the launch re-queue skips a stopped photo")
        _ = await makeRunner(retry: retry).makeRetryableWorkEligibleNow()
        _ = await makeRunner(retry: retry).runUntilDrained()
        XCTAssertEqual(state(of: entry), .failedPermanent, "Back Up Now never retries a stopped photo")
        XCTAssertEqual(uploader.requests.count, 8)
    }

    func testAManualRetryOnTheSameDayAddsNoRound() async throws {
        let entry = seedEntry("refused.jpg")
        uploader.rejectedNames = ["refused.jpg"]
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 2)

        for _ in 1...5 {
            _ = await makeRunner(retry: retry).runUntilDrained()
            XCTAssertEqual(state(of: entry), .failed)
            clock.advance(by: 3600)
            _ = await makeRunner(retry: retry).makeRetryableWorkEligibleNow()
        }

        XCTAssertEqual(try refusal(of: entry)?.serviceRejection?.rounds, 1)
        XCTAssertNotEqual(state(of: entry), .failedPermanent)
    }

    func testAnotherFailureStartsTheRefusalRoundsAgain() async throws {
        let entry = seedEntry("refused.jpg")
        uploader.rejectedNames = ["refused.jpg"]
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 2)
        await parkAndRelaunch(after: 24, retry: retry)
        XCTAssertEqual(try refusal(of: entry)?.serviceRejection?.rounds, 1)

        _ = await makeRunner(uploader: MockUploader(failNames: ["refused.jpg"]), retry: retry).runUntilDrained()

        XCTAssertEqual(state(of: entry), .failed)
        XCTAssertNil(try refusal(of: entry)?.serviceRejection, "a different failure is not the same refusal")
    }

    func testAnotherFailureBeforeParkingRestartsTheRefusalRounds() async throws {
        let entry = seedEntry("refused.jpg")
        uploader.rejectedNames = ["refused.jpg"]
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 2)
        await parkAndRelaunch(after: 24, retry: retry)
        XCTAssertEqual(try refusal(of: entry)?.serviceRejection?.rounds, 1)
        let otherFailure = MockUploader(
            workDuration: .milliseconds(1), deliverProgress: false, failNames: ["refused.jpg"])

        _ = await makeRunner(uploader: otherFailure, retry: retry).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(otherFailure.requests.count, 1)
        let between = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(between.state, .discovered, "the other failure has not parked")
        XCTAssertEqual(between.attempts, 1)
        XCTAssertNil(BackupIssueRecord.decode(between.lastError)?.serviceRejection)

        clock.advance(by: 1)
        _ = await makeRunner(retry: retry).runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: entry), .failed)
        XCTAssertEqual(try refusal(of: entry)?.serviceRejection?.rounds, 1, "the earlier round was reset")
        XCTAssertEqual(uploader.requests.count, 3, "two refusals in the first round and one after the other failure")
    }

    func testANewRevisionOfAStoppedPhotoBacksUp() async throws {
        // The stopped row is the older revision; the resolver reports the edited photo as the current one.
        var stopped = seedEntry("refused.jpg", state: .failedPermanent, attempts: 2, revisionOffset: -1)
        stopped.lastError =
            BackupIssueRecord(
                kind: .remoteService, detail: L10n.string("backup.fail_reason_generic"),
                serviceRejection: .init(
                    rounds: 3, firstRoundAt: clock.now.addingTimeInterval(-72 * 3600), lastRoundAt: clock.now)
            ).persistedValue
        queueStore.upsert(stopped)
        let edited = seedEntry("refused.jpg")

        _ = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: edited), .completed)
        XCTAssertNil(state(of: stopped), "the backed-up edit replaces the stopped revision")
        XCTAssertEqual(uploader.requests.count, 1)
    }

    func testRetryableServiceFailureDoesNotExhaustItemBudget() async throws {
        let entry = seedEntry("server-flaky.jpg")
        let flakyUploader = MockUploader(
            workDuration: .milliseconds(1),
            deliverProgress: false,
            serviceFailures: ["server-flaky.jpg": 5]
        )

        let runner = makeRunner(
            uploader: flakyUploader,
            retry: BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 2)
        )
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(flakyUploader.requests.count, 6)
        XCTAssertEqual(progress.failed, 0, "temporary service failures must never strand valid media")
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
        XCTAssertEqual(
            clock.sleeps.filter { $0 >= 1 }, [1, 2, 4, 8, 16],
            "service retries use durable capped backoff without consuming the item budget")
    }

    func testEnvironmentalBackoffOrdinalSurvivesRunnerRecreation() async throws {
        let entry = seedEntry("recreated-runner.jpg")
        let flakyUploader = MockUploader(
            workDuration: .milliseconds(1),
            deliverProgress: false,
            serviceFailures: ["recreated-runner.jpg": 2]
        )
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 2)

        _ = await makeRunner(uploader: flakyUploader, retry: retry)
            .runUntilDrained(mode: .eligibleOnly)
        var stored = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        var issue = try XCTUnwrap(BackupIssueRecord.decode(stored.lastError))
        XCTAssertEqual(issue.automaticRetryAttempt, 1)
        XCTAssertEqual(issue.nextAttemptAt, clock.now.addingTimeInterval(1))
        XCTAssertEqual(stored.attempts, 0)

        clock.advance(by: 1)
        _ = await makeRunner(uploader: flakyUploader, retry: retry)
            .runUntilDrained(mode: .eligibleOnly)
        stored = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        issue = try XCTUnwrap(BackupIssueRecord.decode(stored.lastError))
        XCTAssertEqual(issue.automaticRetryAttempt, 2)
        XCTAssertEqual(issue.nextAttemptAt, clock.now.addingTimeInterval(2))
        XCTAssertEqual(stored.attempts, 0)

        clock.advance(by: 2)
        let recovered = await makeRunner(uploader: flakyUploader, retry: retry)
            .runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(recovered.uploaded, 1)
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testNetworkAndServiceFailuresShareOneEnvironmentalBackoffSequence() async throws {
        let entry = seedEntry("mixed-outage.jpg")
        let flakyUploader = MockUploader(
            workDuration: .milliseconds(1),
            deliverProgress: false,
            networkFailures: ["mixed-outage.jpg": 1],
            serviceFailures: ["mixed-outage.jpg": 1]
        )

        let progress = await makeRunner(uploader: flakyUploader).runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
        XCTAssertEqual(
            clock.sleeps.filter { $0 >= 1 }, [1, 2],
            "switching from a timeout to a Proton 503 must not reset automatic backoff")
    }

    func testEnvironmentalBackoffCapsWithoutParkingValidItem() async throws {
        let entry = seedEntry("long-outage.jpg")
        let flakyUploader = MockUploader(
            workDuration: .milliseconds(1),
            deliverProgress: false,
            serviceFailures: ["long-outage.jpg": 7]
        )
        let retry = BackupRetryPolicy(baseDelay: 1, maxDelay: 4, maxAttempts: 2)

        let progress = await makeRunner(uploader: flakyUploader, retry: retry).runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0)
        XCTAssertEqual(clock.sleeps.filter { $0 >= 1 }, [1, 2, 4, 4, 4, 4, 4])
    }

    func testLegacyThrottleDoesNotOwnCriticalHeavyWorkAdmission() async throws {
        let entry = seedEntry("hot.jpg")

        let runner = makeRunner(throttleInputs: { BackupThrottleInputs(thermalLevel: .critical) })
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(
            state(of: entry), .completed,
            "the legacy network throttle does not own local heavy-work admission")
        XCTAssertEqual(progress.uploaded, 1)
    }

    func testAutomaticBackgroundBackupCompletesWithReducedCacheBudget() async throws {
        let entry = seedEntry("background.jpg")
        resolver.setDeferredMaterialization(for: entry.source.identifier)
        let runtimeState = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(executionOpportunity: .backgroundPermitted))
        await MainActor.run {
            MemoryPressureGovernor(runtimeState: runtimeState).update(MemoryConditions(isBackgrounded: true))
        }
        let coordinator = LibraryResourceCoordinator(runtimeState: runtimeState)
        let budget = await coordinator.budget(
            for: LibraryWorkRequest(workload: .backupMaterialization, intent: .automatic))
        XCTAssertTrue(budget.isAdmitted)
        guard budget.isAdmitted else { return }

        let progress = await makeRunner(resourceCoordinator: coordinator).runUntilDrained(
            mode: .eligibleOnly, workIntent: .automatic
        )

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(resolver.materializeCount(for: entry.source.identifier), 1)
        XCTAssertEqual(runtimeState.snapshot().memoryBudgetTier, .reduced)
        let metrics = await coordinator.metrics()
        XCTAssertGreaterThanOrEqual(metrics.permitsAcquired, 2)
        XCTAssertEqual(metrics.permitsAcquired, metrics.permitsReleased)
    }

    func testCancellingBeforeMaterializationKeepsTheSavedClaim() async throws {
        let entry = seedEntry(
            "waiting-for-permit.jpg", attempts: 1,
            source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "permit-photo"))
        let proof = UploadRemoteCommitReconciliation(
            source: entry.source,
            identity: UploadIdentity(
                correctedName: entry.originalFilename, nameHash: "nh", sha1Hex: String(repeating: "0", count: 40),
                sha1Digest: Data(repeating: 0, count: 20), contentHash: "ch"),
            receipt: UploadRemoteCommitReceipt(remoteVolumeID: "vol", remoteLinkID: "earlier-upload"))
        XCTAssertTrue(
            queueStore.markNeedsRemoteReconciliation(
                source: entry.source, revision: entry.revision, reconciliation: proof, lastError: nil,
                updatedAt: entry.updatedAt))
        let before = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        let (enqueues, enqueued) = AsyncStream<Void>.makeStream()
        let runtimeState = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical))
        let coordinator = LibraryResourceCoordinator(
            runtimeState: runtimeState,
            monotonicNow: {
                enqueued.yield()
                return 0
            })
        let inputs = BackupNetworkBox(BackupThrottleInputs(isAppInBackground: true))
        let runner = makeRunner(
            identityResolver: FakeIdentityResolver(), resourceCoordinator: coordinator,
            throttleInputs: { inputs.current })
        let pass = Task { await runner.runUntilDrained(mode: .eligibleOnly) }
        defer { pass.cancel() }
        var waiting = enqueues.makeAsyncIterator()
        _ = await waiting.next()
        XCTAssertEqual(state(of: entry), .checking)

        pass.cancel()
        _ = await pass.value

        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 0)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(try queueStore.entry(for: entry.source, revision: entry.revision), before)

        #if DEBUG
            let queue = queueStore!
            let newer = UploadBackupSyncQueueEntry(
                source: entry.source, revision: .init(rawValue: entry.revision.rawValue + 1),
                originalFilename: entry.originalFilename, state: .checking, attempts: 2,
                remoteCommitReconciliation: proof, updatedAt: clock.now)
            let lateRunner = makeRunner(
                identityResolver: FakeIdentityResolver(),
                resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()),
                throttleInputs: { inputs.current })
            let cancelAtRead: @Sendable () -> Void = {
                _ = queue.upsert(newer)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            await BackupSyncRunner.$beforeFirstResourceRead.withValue(cancelAtRead) {
                _ = await lateRunner.runUntilDrained(mode: .eligibleOnly)
            }
            XCTAssertEqual(try queue.entry(for: entry.source, revision: entry.revision), before)
            XCTAssertEqual(try queue.entry(for: newer.source, revision: newer.revision), newer)
            XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 0)
            XCTAssertTrue(uploader.requests.isEmpty)

            XCTAssertTrue(queue.remove(source: newer.source, revision: newer.revision))
            resolver.set(.cancelTaskWhileResolving, for: entry.source.identifier)
            let startedRunner = makeRunner(
                identityResolver: FakeIdentityResolver(),
                resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()),
                throttleInputs: { inputs.current })
            _ = await startedRunner.runUntilDrained(mode: .eligibleOnly)
            let ended = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 1)
            XCTAssertEqual(ended.state, .discovered, "an already started resolver uses ordinary requeueing")
            XCTAssertNil(ended.remoteCommitReconciliation, "the pre-resolver restore no longer applies")
            XCTAssertTrue(uploader.requests.isEmpty)
        #endif
    }

    func testEnforcedCoordinatorDefersAutomaticBackupHeavyWorkUntilStableRecovery() async throws {
        let entry = seedEntry("coordinated.jpg")
        let runtimeState = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical))
        let coordinator = LibraryResourceCoordinator(
            runtimeState: runtimeState,
            recoveryDelay: .milliseconds(20)
        )
        await coordinator.startObserving()
        let runner = makeRunner(resourceCoordinator: coordinator)

        let drain = Task {
            await runner.runUntilDrained(mode: .eligibleOnly, workIntent: .automatic)
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(resolver.resolveCount(for: entry.source.identifier), 0)
        XCTAssertTrue(uploader.requests.isEmpty)
        let pausedMetrics = await coordinator.metrics()
        XCTAssertEqual(pausedMetrics.policyPauses, 1)

        runtimeState.update { $0.thermalLevel = .nominal }
        let progress = await drain.value
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1)
        let finalMetrics = await coordinator.metrics()
        XCTAssertGreaterThanOrEqual(finalMetrics.permitsAcquired, 2)
        XCTAssertEqual(finalMetrics.permitsAcquired, finalMetrics.permitsReleased)
    }

    func testEnforcedCoordinatorAllowsOneFileManualBackupAtSeriousPressure() async throws {
        let entry = seedEntry("manual-hot.jpg")
        let runtimeState = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .serious))
        let coordinator = LibraryResourceCoordinator(runtimeState: runtimeState)
        let runner = makeRunner(resourceCoordinator: coordinator)

        let progress = await runner.runUntilDrained(
            mode: .eligibleOnly,
            workIntent: .userInitiated
        )

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1)
        let metrics = await coordinator.metrics()
        XCTAssertGreaterThanOrEqual(metrics.permitsAcquired, 2)
        XCTAssertEqual(metrics.permitsAcquired, metrics.permitsReleased)
    }

    func testConcurrentIdenticalContentUploadsExactlyOnce() async throws {
        let first = seedEntry("copy-a.jpg")
        let second = seedEntry("copy-b.jpg")
        hasher.contentSeeds["/backup/copy-a.jpg"] = "identical-bytes"
        hasher.contentSeeds["/backup/copy-b.jpg"] = "identical-bytes"
        let slowUploader = MockUploader(workDuration: .milliseconds(40), deliverProgress: false)

        let runner = makeRunner(uploader: slowUploader, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(
            slowUploader.requests.count, 1,
            "identical bytes in the same wave must coalesce to one upload")
        XCTAssertEqual(progress.uploaded, 1)
        XCTAssertEqual(progress.alreadyBackedUp, 1)
        XCTAssertEqual(progress.backedUp, 2, "both sources must end up proven backed up")
        let states = [state(of: first), state(of: second)]
        XCTAssertTrue(states.contains(.completed) && states.contains(.alreadyBackedUp), "got \(states)")
    }

    func testLivePhotoCompoundUploadsPairedVideoWithPrimaryReference() async throws {
        let entry = seedEntry("live.heic")
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        let tagAdder = SpyTagAdder()

        let runner = makeRunner(tagAdder: tagAdder)
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(
            uploader.requests.map(\.name), ["live.heic", "live.mov"],
            "the paired video uploads after its primary")
        XCTAssertEqual(
            uploader.requests.map(\.tags),
            [
                [],
                [],
            ], "neither part carries the Live Photo tag at upload; the tag is added after settlement")
        XCTAssertEqual(tagAdder.calls.map(\.tags), [[PhotoTag.livePhotos.rawValue]])
        XCTAssertEqual(tagAdder.calls.first?.uid.nodeID, testUID("live.heic").nodeID)
        XCTAssertEqual(tagAdder.calls.count, 1, "the still earns the Live Photo tag once, after both parts settle")
        let pairedRequest = try XCTUnwrap(uploader.requests.last)
        XCTAssertEqual(
            pairedRequest.mainPhotoUID, testUID("live.heic"),
            "the paired video must reference its freshly-uploaded primary")
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1, "a compound is ONE user-facing item")
        let record = stateStore.record(
            for: entry.source, revision: UploadBackupRevision(date: resolver.defaultModified)
        )
        XCTAssertEqual(record?.isComplete, true)
        XCTAssertEqual(record?.resourceCount, 2)
    }

    // MARK: - Edited photos replace their earlier upload

    private struct ReplacementHarness {
        let journal: EditReplacementJournalFileStore
        let pipeline: UploadDedupePipeline
        let remote: FakeEditReplacementRemote
        let replacement: EditedPhotoReplacement
    }

    func testItemReplacementReadCancellationRetriesWithoutRetiringTheJournalOrCancellingThePass() async throws {
        let harness = try makeReplacementHarness()
        let entry = seedLibraryEntry("replacement-cancel.heic")
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: entry.source.identifier)
        let old = PhotoUID(volumeID: "vol", nodeID: "unproven-old")
        try harness.journal.addSuperseded(old, for: entry.source)
        // This revision is the original after an undo, so it replaces the earlier uploaded edit.
        try harness.journal.recordUpload(edited: true, for: entry.source)
        harness.remote.active = [old]
        checker.compoundErrorsByMainLinkID[old.nodeID] = [URLError(.cancelled)]
        let runner = makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        do {
            try await runner.checkCancellation()
        } catch { XCTFail("replacement cancellation belongs to its item: \(error)") }
        XCTAssertEqual(harness.journal.entry(for: entry.source).allSuperseded, [old])
        XCTAssertTrue(harness.remote.trashCalls.isEmpty)
        let deferred = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(deferred.attempts, 0)
        let issue = try XCTUnwrap(BackupIssueRecord.decode(deferred.lastError))
        XCTAssertEqual(issue.detail, UploadError.cancelled.errorDescription)
        XCTAssertEqual(issue.automaticRetryAttempt, 1)
        XCTAssertEqual(deferred.updatedAt, issue.nextAttemptAt)
        XCTAssertEqual(uploader.requests.map(\.name), ["replacement-cancel.heic"])
        clock.advance(by: 1000)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(uploader.requests.map(\.name), ["replacement-cancel.heic"], "retry keeps the committed upload")
    }

    /// A queue that cannot drop the settled earlier revisions of a replaced photo keeps the row retryable with the fixed
    /// text of its internal failure, and trashes nothing (#1159).
    func testAFailedRemovalOfTheSettledRevisionsParksTheReplacementWithTheFixedText() async throws {
        let harness = try makeReplacementHarness()
        let entry = seedLibraryEntry("replacement-queue.heic")
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: entry.source.identifier)
        let old = PhotoUID(volumeID: "vol", nodeID: "queue-old")
        try harness.journal.addSuperseded(old, for: entry.source)
        try harness.journal.recordUpload(edited: true, for: entry.source)
        harness.remote.active = [old]
        let spy = SpyQueueStore(inner: queueStore, log: BackupEventLog())
        spy.refusesSettledRevisionRemoval = true

        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement, queue: spy)
            .runUntilDrained(mode: .eligibleOnly)

        XCTAssertTrue(harness.remote.trashCalls.isEmpty, "the earlier upload stays until the queue can follow")
        let issue = try storedIssue(of: entry)
        XCTAssertEqual(issue.kind, .remoteService)
        XCTAssertEqual(issue.detail, "Backup queue could not be updated")
    }

    private func makeReplacementHarness() throws -> ReplacementHarness {
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: tempDir))
        let pipeline = UploadDedupePipeline(
            store: identityStore, hasher: hasher, checker: checker, replacementJournal: journal,
            now: { [clock] in clock!.now })
        let remote = FakeEditReplacementRemote()
        // The original secondary has the bytes of the earlier unedited primary.
        hasher.contentSeeds["/library/IMG_1#IMG_1.HEIC"] = "/library/IMG_1"
        let replacement = EditedPhotoReplacement(
            remote: remote, albums: FakeAlbumCarryOver(), relations: checker, identities: identityStore,
            journal: journal)
        // The server names every upload that referenced a main photo as one of its related photos, and each upload
        // creates a new photo even when its name uploaded before.
        uploader.distinctNodesForRepeatedNames = true
        checker.relatedLinkIDsProvider = { [uploader] mainLinkID in
            Set(uploader!.uploaded.filter { $0.request.mainPhotoUID?.nodeID == mainLinkID }.map(\.uid.nodeID))
        }
        checker.compoundProvider = { [uploader, unowned checker] mainLinkID in
            let trashed = Set(
                checker!.remoteItemsByNameHash.values.joined().filter { $0.linkState == .trashed }.map(\.linkID))
            let files = uploader!.uploaded.map { upload in
                let request = upload.request
                return (
                    main: request.mainPhotoUID?.nodeID ?? upload.uid.nodeID,
                    file: UploadRemoteCompound.File(
                        linkID: upload.uid.nodeID,
                        contentHash: "ch(\(UploadContentSHA1.hexString(digest: request.expectedSHA1 ?? Data())))",
                        nameHash: request.name, mimeType: request.mediaType)
                )
            }.filter { $0.main == mainLinkID && !trashed.contains($0.file.linkID) }.map(\.file)
            guard let main = files.first(where: { $0.linkID == mainLinkID }) else { return nil }
            return .init(
                main: main, related: files.filter { $0.linkID != mainLinkID }, tags: [], externalIdentifier: nil,
                captureDate: nil, modificationDate: nil)
        }
        remote.uploads = { [uploader] in Set(uploader!.uploaded.map(\.uid)) }
        // The duplicate check reads link states from the same fake that the replacement trashes in. A copy that this
        // run uploaded is active until the replacement trashes it, as on the server.
        checker.linkActivityProvider = { [remote, uploader] linkID in
            if remote.active.contains(where: { $0.nodeID == linkID }) { return true }
            let uploaded = uploader!.uploaded.contains { $0.uid.nodeID == linkID }
            return uploaded && !remote.trashCalls.joined().contains { $0.nodeID == linkID }
        }
        return ReplacementHarness(journal: journal, pipeline: pipeline, remote: remote, replacement: replacement)
    }

    private func seedLibraryEntry(_ name: String, revisionOffset: Int64 = 0) -> UploadBackupSyncQueueEntry {
        let entry = UploadBackupSyncQueueEntry(
            source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "/library/IMG_1"),
            revision: UploadBackupRevision(
                rawValue: UploadBackupRevision(date: resolver.defaultModified).rawValue + revisionOffset),
            originalFilename: name,
            byteCount: 4,
            state: .discovered,
            attempts: 0,
            updatedAt: clock.now.addingTimeInterval(-60)
        )
        queueStore.upsert(entry)
        return entry
    }

    /// Uploads IMG_1.HEIC with a Live Photo video, then edits the photo in the library: new bytes, new name, and
    /// the original becomes a secondary of the edit.
    private func uploadThenEdit(
        _ harness: ReplacementHarness, keepsOriginal: Bool = true
    ) async -> UploadBackupSyncQueueEntry {
        let first = seedLibraryEntry("IMG_1.HEIC")
        resolver.setSecondaries(["IMG_1.MOV"], for: first.source.identifier)
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_1.HEIC", "IMG_1.MOV"])
        XCTAssertTrue(harness.remote.trashCalls.isEmpty, "a first upload replaces nothing")

        hasher.contentSeeds[first.source.identifier] = "rotated"
        harness.remote.active = [testUID("IMG_1.HEIC"), testUID("IMG_1.JPG")]
        if keepsOriginal {
            resolver.setSecondaries(["IMG_1.HEIC", "IMG_1.MOV"], for: first.source.identifier)
            resolver.setSecondaryResource(.photoKit(role: "originalPhoto", ordinal: 0), forName: "IMG_1.HEIC")
        }
        return seedLibraryEntry("IMG_1.JPG", revisionOffset: 1)
    }

    func testUploadEvidenceCarriesOnlyTheRevisionsSupersededMain() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        let historical = PhotoUID(volumeID: "vol", nodeID: "restored-history")
        try harness.journal.addSuperseded(historical, for: edited.source)
        try harness.journal.settle(
            [historical.nodeID], related: ["historical-video"], trashed: true, for: edited.source)
        let pending = try XCTUnwrap(
            PendingBackupManifestStore(url: tempDir.appendingPathComponent("pending-evidence.sqlite")))
        defer { pending.close() }
        let recorder = PendingBackupEventRecorder(store: pending)
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement, events: recorder)
            .runUntilDrained()
        XCTAssertEqual(state(of: edited), .completed)
        let record = try XCTUnwrap(
            recorder.replacementLedger.evidence(for: PendingSourceKey(edited.source), revision: edited.revision))
        XCTAssertEqual(record.replaces?.map(\.nodeID), [testUID("IMG_1.HEIC").nodeID])
        XCTAssertTrue(
            harness.journal.entry(for: edited.source).superseded.isEmpty, "the journal has already retired the main")
    }

    func testCosmeticSettlementDoesNotRetryFinishedUploadOrChangeTrash() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        let events = SpyBackupItemEvents(queue: queueStore)
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement, events: events)
            .runUntilDrained()
        XCTAssertTrue(events.events.contains(.settlement(edited.source.identifier)))
        XCTAssertEqual(state(of: edited), .completed)
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]])
        XCTAssertEqual(
            uploader.requests.map(\.name), ["IMG_1.HEIC", "IMG_1.MOV", "IMG_1.JPG", "IMG_1.HEIC", "IMG_1.MOV"])
    }

    func testAnEditedPhotoReplacesItsEarlierUploadAndKeepsItsSecondariesUnderTheNewPhoto() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        // The resource structure of the unedited photo, as the preflight index remembers it.
        let unedited = UploadBackupRevision(rawValue: 1)
        stateStore.upsert(
            UploadBackupAssetRecord(
                source: edited.source, revision: unedited, resourceCount: 2, pendingResourceCount: 0,
                updatedAt: clock.now))

        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()

        XCTAssertEqual(
            uploader.requests.map(\.name), ["IMG_1.HEIC", "IMG_1.MOV", "IMG_1.JPG", "IMG_1.HEIC", "IMG_1.MOV"],
            "the original and the video upload again: their earlier copies leave with the earlier photo")
        XCTAssertEqual(uploader.requests.last?.mainPhotoUID, testUID("IMG_1.JPG"))
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]])
        XCTAssertEqual(state(of: edited), .completed)
        XCTAssertNil(
            stateStore.record(for: edited.source, revision: unedited),
            "the earlier upload is trashed, so undoing the edit must reach the duplicate check again")
        XCTAssertNotNil(
            stateStore.record(for: edited.source, revision: UploadBackupRevision(date: resolver.defaultModified)))
        XCTAssertEqual(
            harness.journal.entry(for: edited.source),
            EditReplacementJournalEntry(
                superseded: [], retired: [testUID("IMG_1.HEIC").nodeID, testUID("IMG_1.MOV").nodeID],
                uploadedEdit: true, proven: [testUID("IMG_1.HEIC").nodeID]))
    }

    func testAnEditedPhotoNamesTheUploadItReplacesForOtherDevices() async throws {
        let harness = try makeReplacementHarness()
        _ = await uploadThenEdit(harness)
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()

        let lineage = UploadLineageMarker.sectionName
        let first = try XCTUnwrap(uploader.requests.first)
        XCTAssertEqual(first.name, "IMG_1.HEIC")
        XCTAssertFalse(first.additionalMetadata.contains { $0.name == lineage }, "a first upload replaces nothing")
        let edit = try XCTUnwrap(uploader.requests.first { $0.name == "IMG_1.JPG" })
        let section = try XCTUnwrap(edit.additionalMetadata.first { $0.name == lineage })
        let marker = try XCTUnwrap(JSONSerialization.jsonObject(with: section.utf8JsonValue) as? [String: Any])
        XCTAssertEqual(marker["V"] as? Int, 1)
        XCTAssertEqual(marker["Reason"] as? String, "edit")
        XCTAssertEqual(marker["Replaces"] as? [String], [testUID("IMG_1.HEIC").nodeID])
        XCTAssertTrue(
            uploader.requests.filter { $0.mainPhotoUID != nil }
                .allSatisfy { request in !request.additionalMetadata.contains { $0.name == lineage } },
            "related files carry no marker")
    }

    func testAFailedTrashRetriesWithoutUploadingTheEditedPhotoAgain() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        harness.remote.trashFailures = 1

        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()

        XCTAssertEqual(
            uploader.requests.map(\.name), ["IMG_1.HEIC", "IMG_1.MOV", "IMG_1.JPG", "IMG_1.HEIC", "IMG_1.MOV"])
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]])
        XCTAssertEqual(state(of: edited)?.isTerminalSuccess, true)
    }

    func testTemporaryOutagesKeepTheOriginalDeadlineForAnUnreadableCompound() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        checker.compoundProvider = nil
        let runner = makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let began = try XCTUnwrap(storedRecord(of: edited).waitingSince)
        let link = testUID("IMG_1.HEIC").nodeID
        checker.compoundErrorsByMainLinkID[link] = [
            URLError(.timedOut), UploadError.retryableBackend(code: 503, message: "busy"),
        ]
        clock.advance(by: 3_600)
        for (kind, delay) in [(BackupIssueKind.network, 1.0), (.remoteService, 2.0)] {
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            let retry = try storedRecord(of: edited)
            XCTAssertEqual(retry.kind, kind)
            XCTAssertEqual(retry.nextAttemptAt, clock.now.addingTimeInterval(delay))
            XCTAssertEqual(retry.waitingSince, began)
            XCTAssertTrue(BackupItemOutcome.isWaitingForOriginal(retry.detail))
            clock.advance(by: delay)
        }

        clock.advance(by: began.addingTimeInterval(BackupItemOutcome.longWaitThreshold).timeIntervalSince(clock.now))
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: edited), .failed)
        XCTAssertFalse(harness.journal.entry(for: edited.source).allSuperseded.isEmpty)
        XCTAssertTrue(harness.remote.trashCalls.isEmpty)
    }

    func testAnUnreadableCompoundParksAfterAWeekEvenWhenTheLastStateReadFails() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        checker.compoundProvider = nil
        let runner = makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: edited), .discovered)

        let began = try XCTUnwrap(storedRecord(of: edited).waitingSince)
        checker.onCompoundRead = { [unowned checker = checker!] _ in
            checker.linkVisibilityError = UploadError.internalFailure(.linkVisibilityIncomplete)
        }
        clock.advance(by: BackupItemOutcome.longWaitThreshold)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertNotNil(checker.linkVisibilityError)
        XCTAssertEqual(state(of: edited), .failed)
        let parked = try storedRecord(of: edited)
        XCTAssertEqual(parked.waitingSince, began)
        XCTAssertTrue(BackupItemOutcome.isWaitingForOriginal(parked.detail))
        XCTAssertEqual(
            BackupPhotoGroup.of(state: .failed, record: parked, sourceKind: .photoLibraryAsset), .incompleteInProton)
        XCTAssertEqual(queueStore.requeueFailed(updatedAt: clock.now, attempts: 7), 0)
        XCTAssertEqual(state(of: edited), .failed)
        XCTAssertGreaterThan(queueStore.makeRetryableWorkEligible(updatedAt: clock.now), 0)
        XCTAssertEqual(state(of: edited), .discovered)
        XCTAssertFalse(harness.journal.entry(for: edited.source).allSuperseded.isEmpty)
        XCTAssertTrue(harness.remote.trashCalls.isEmpty)
    }

    func testAnEditWithoutItsOriginalKeepsTheEarlierUpload() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness, keepsOriginal: false)
        let runner = makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertTrue(harness.remote.trashCalls.isEmpty, "the earlier upload may be the only copy of the original")
        // The marker names the earlier upload already. It stays active until the original arrives, and a reader
        // counts only a named link outside the library as replaced.
        let section = try XCTUnwrap(
            try XCTUnwrap(uploader.requests.first { $0.name == "IMG_1.JPG" }).additionalMetadata
                .first { $0.name == UploadLineageMarker.sectionName })
        let marker = try XCTUnwrap(JSONSerialization.jsonObject(with: section.utf8JsonValue) as? [String: Any])
        XCTAssertEqual(marker["Replaces"] as? [String], [testUID("IMG_1.HEIC").nodeID])
        let waiting = try XCTUnwrap(queueStore.entry(for: edited.source, revision: edited.revision))
        XCTAssertEqual(waiting.state, .discovered)
        XCTAssertEqual(waiting.attempts, edited.attempts)
        XCTAssertEqual(waiting.updatedAt.timeIntervalSince(clock.now), 64)
        let issue = try XCTUnwrap(BackupIssueRecord.decode(waiting.lastError))
        XCTAssertEqual(BackupFailedItem(entry: waiting, now: clock.now).category, .automatic)
        XCTAssertEqual(
            BackupFailedItem(entry: waiting, now: clock.now).reason, L10n.string("backup.issue_waiting_original"))
        XCTAssertEqual(issue.nextAttemptAt, waiting.updatedAt)
        XCTAssertEqual(issue.detail, "backup.issue_waiting_original", "the reason does not depend on the language")
        XCTAssertEqual(issue.waitingSince, clock.now, "the wait for the original begins now")
        XCTAssertEqual(
            stateStore.record(for: edited.source, revision: UploadBackupRevision(date: resolver.defaultModified))?
                .isComplete, false,
            "an incomplete replacement must not count as backed up")
        XCTAssertEqual(
            harness.journal.entry(for: edited.source).superseded.map(\.nodeID), [testUID("IMG_1.HEIC").nodeID],
            "an upload that holds the original replaces the earlier photo later")

        let requests = uploader.requests.count
        clock.advance(by: 63)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(uploader.requests.count, requests, "the retry date prevents another early pass")
        XCTAssertEqual(state(of: edited), .discovered)

        resolver.setSecondaries(["IMG_1.HEIC", "IMG_1.MOV"], for: edited.source.identifier)
        resolver.setSecondaryResource(.photoKit(role: "originalPhoto", ordinal: 0), forName: "IMG_1.HEIC")
        clock.advance(by: 2)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: edited)?.isTerminalSuccess, true)
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]])
        XCTAssertEqual(uploader.requests.filter { $0.name == "IMG_1.JPG" }.count, 1)
    }

    func testAnEditThatWaitedInAnEarlierBuildKeepsItsWaitCount() async throws {
        let harness = try makeReplacementHarness()
        var edited = await uploadThenEdit(harness, keepsOriginal: false)
        // An earlier build stored its own sentence as the reason of the wait.
        edited.lastError =
            BackupIssueRecord(
                kind: .unknown,
                detail: "The edited photo is waiting for its original resources. Backup will retry automatically.",
                nextAttemptAt: clock.now, automaticRetryAttempt: 2
            ).persistedValue
        XCTAssertTrue(queueStore.upsert(edited))

        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained(mode: .eligibleOnly)

        let waiting = try XCTUnwrap(queueStore.entry(for: edited.source, revision: edited.revision))
        XCTAssertEqual(waiting.state, .discovered)
        XCTAssertEqual(BackupIssueRecord.decode(waiting.lastError)?.automaticRetryAttempt, 3)
    }

    func testAnEditWaitsWhileItsLivePhotoVideoExistsOnlyUnderTheEarlierMain() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        resolver.setSecondaries(["IMG_1.HEIC"], for: edited.source.identifier)
        let runner = makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        let waiting = try XCTUnwrap(queueStore.entry(for: edited.source, revision: edited.revision))
        XCTAssertEqual(waiting.state, .discovered)
        XCTAssertEqual(waiting.attempts, 0)
        XCTAssertTrue(harness.remote.trashCalls.isEmpty, "the original video still needs the earlier main")
        XCTAssertFalse(harness.journal.entry(for: edited.source).superseded.isEmpty)

        resolver.setSecondaries(["IMG_1.HEIC", "IMG_1.MOV"], for: edited.source.identifier)
        clock.advance(by: waiting.updatedAt.timeIntervalSince(clock.now) + 1)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(state(of: edited)?.isTerminalSuccess, true)
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]])
        XCTAssertEqual(uploader.requests.filter { $0.name == "IMG_1.JPG" }.count, 1)
    }

    func testUndoingAnEditReplacesTheEditWithTheOriginal() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadThenEdit(harness)
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]])

        // Undo in Photos: the original bytes, the Live Photo video, and no edit evidence.
        hasher.contentSeeds[edited.source.identifier] = nil
        resolver.setSecondaries(["IMG_1.MOV"], for: edited.source.identifier)
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: edited.source.identifier)
        harness.remote.active = [testUID("IMG_1.JPG")]
        let undone = seedLibraryEntry("IMG_1.HEIC", revisionOffset: 2)
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()

        XCTAssertEqual(state(of: undone), .completed)
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")], [testUID("IMG_1.JPG")]])
        XCTAssertFalse(harness.journal.entry(for: edited.source).lastUploadWasEdit)
    }

    func testOtherBytesOfAnUneditedPhotoNameNoReplacement() async throws {
        let harness = try makeReplacementHarness()
        let first = seedLibraryEntry("IMG_1.HEIC")
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: first.source.identifier)
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()

        // Photos delivers other bytes of the same unedited photo, for example after an iCloud download.
        hasher.contentSeeds[first.source.identifier] = "redelivered"
        harness.remote.active = [testUID("IMG_1.HEIC")]
        let redelivered = seedLibraryEntry("IMG_1-1.HEIC", revisionOffset: 1)
        _ = await makeRunner(identityResolver: harness.pipeline, editReplacement: harness.replacement)
            .runUntilDrained()

        XCTAssertEqual(state(of: redelivered), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_1.HEIC", "IMG_1-1.HEIC"])
        XCTAssertTrue(harness.remote.trashCalls.isEmpty, "both photos stay")
        XCTAssertTrue(harness.journal.entry(for: redelivered.source).isEmpty)
        XCTAssertFalse(
            uploader.requests.contains { request in
                request.additionalMetadata.contains { $0.name == UploadLineageMarker.sectionName }
            }, "an upload that keeps its earlier upload names no replacement")
    }

    /// Uploads the series IMG_1.HEIC with the frames IMG_2.HEIC and IMG_3.HEIC, then edits its main frame: new
    /// bytes, a new name, and the original becomes a secondary of the edit. The earlier frames stay active rows with
    /// the same bytes under the earlier main photo.
    private func uploadSeriesThenEdit(_ harness: ReplacementHarness) async -> UploadBackupSyncQueueEntry {
        let first = seedLibraryEntry("IMG_1.HEIC")
        resolver.setBurstMembers(["IMG_2.HEIC", "IMG_3.HEIC"], for: first.source.identifier)
        _ = await makeRunner(
            tagAdder: SpyTagAdder(), identityResolver: harness.pipeline, editReplacement: harness.replacement
        ).runUntilDrained()
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_1.HEIC", "IMG_2.HEIC", "IMG_3.HEIC"])
        for frame in ["IMG_2.HEIC", "IMG_3.HEIC"] {
            checker.remoteItemsByNameHash["nh(\(frame))"] = [
                RemotePhotoDuplicate(
                    nameHash: "nh(\(frame))", contentHash: expectedContentHash(path: "/library/IMG_1#\(frame)"),
                    linkState: .active, linkID: testUID(frame).nodeID)
            ]
        }

        hasher.contentSeeds[first.source.identifier] = "rotated"
        harness.remote.active = [testUID("IMG_1.HEIC"), testUID("IMG_1.JPG")]
        resolver.setSecondaries(["IMG_1.HEIC"], for: first.source.identifier)
        resolver.setSecondaryResource(.photoKit(role: "originalPhoto", ordinal: 0), forName: "IMG_1.HEIC")
        return seedLibraryEntry("IMG_1.JPG", revisionOffset: 1)
    }

    func testAnEditedSeriesReplacesItsEarlierSeries() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadSeriesThenEdit(harness)
        harness.remote.favorites = [testUID("IMG_1.HEIC")]

        _ = await makeRunner(
            tagAdder: SpyTagAdder(), identityResolver: harness.pipeline, editReplacement: harness.replacement
        ).runUntilDrained()

        let edit = Array(uploader.uploaded.dropFirst(3))
        XCTAssertEqual(
            edit.map(\.request.name), ["IMG_1.JPG", "IMG_1.HEIC", "IMG_2.HEIC", "IMG_3.HEIC"],
            "the original and every frame upload again under the edited main photo")
        let main = try XCTUnwrap(edit.first?.uid)
        XCTAssertEqual(edit.dropFirst().map(\.request.mainPhotoUID), Array(repeating: main, count: 3))
        XCTAssertEqual(edit.first?.request.tags, [PhotoTag.bursts.rawValue])
        XCTAssertTrue(
            try XCTUnwrap(edit.first).request.additionalMetadata.contains {
                $0.name == UploadLineageMarker.sectionName
            },
            "the edited series names the series it replaces")
        XCTAssertEqual(
            harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]],
            "only the earlier main photo moves to the trash; the server hides its frames with it")
        XCTAssertEqual(harness.remote.favoriteCalls, [[main]])
        XCTAssertEqual(state(of: edited), .completed)
        XCTAssertTrue(harness.journal.entry(for: edited.source).superseded.isEmpty)
    }

    func testAFrameThatThePersonDeletedStaysDeletedWhenTheSeriesIsEdited() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadSeriesThenEdit(harness)
        checker.remoteItemsByNameHash["nh(IMG_3.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_3.HEIC)", contentHash: expectedContentHash(path: "/library/IMG_1#IMG_3.HEIC"),
                linkState: .trashed, linkID: testUID("IMG_3.HEIC").nodeID)
        ]

        _ = await makeRunner(
            tagAdder: SpyTagAdder(), identityResolver: harness.pipeline, editReplacement: harness.replacement
        ).runUntilDrained()

        XCTAssertEqual(
            uploader.requests.dropFirst(3).map(\.name), ["IMG_1.JPG", "IMG_1.HEIC", "IMG_2.HEIC"],
            "the deleted frame does not come back with the edit")
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")]])
        XCTAssertEqual(state(of: edited), .completed)
    }

    func testUndoingASeriesEditReplacesTheEditedSeries() async throws {
        let harness = try makeReplacementHarness()
        let edited = await uploadSeriesThenEdit(harness)
        _ = await makeRunner(
            tagAdder: SpyTagAdder(), identityResolver: harness.pipeline, editReplacement: harness.replacement
        ).runUntilDrained()
        let editedMain = try XCTUnwrap(uploader.uploaded.first { $0.request.name == "IMG_1.JPG" }?.uid)

        // Undo in Photos: the original bytes and no edit evidence.
        hasher.contentSeeds[edited.source.identifier] = nil
        resolver.setSecondaries([], for: edited.source.identifier)
        resolver.setEditRevision(.revision(UploadBackupRevision(rawValue: 7)), for: edited.source.identifier)
        harness.remote.active = [editedMain]
        let undone = seedLibraryEntry("IMG_1.HEIC", revisionOffset: 2)
        _ = await makeRunner(
            tagAdder: SpyTagAdder(), identityResolver: harness.pipeline, editReplacement: harness.replacement
        ).runUntilDrained()

        let undo = Array(uploader.uploaded.dropFirst(7))
        XCTAssertEqual(undo.map(\.request.name), ["IMG_1.HEIC", "IMG_2.HEIC", "IMG_3.HEIC"])
        let main = try XCTUnwrap(undo.first?.uid)
        XCTAssertEqual(undo.dropFirst().map(\.request.mainPhotoUID), [main, main])
        XCTAssertEqual(harness.remote.trashCalls, [[testUID("IMG_1.HEIC")], [editedMain]])
        XCTAssertEqual(state(of: undone), .completed)
        XCTAssertFalse(harness.journal.entry(for: edited.source).lastUploadWasEdit)
    }

    func testCompoundSecondariesReceiveTheCurrentQueueRevision() async throws {
        let entry = seedEntry("restore-revision.heic")
        resolver.setSecondaries(["restore-revision.mov"], for: entry.source.identifier)
        let pipeline = UploadDedupePipeline(store: identityStore, hasher: hasher, checker: checker)
        let observed = RestoreRevisionRecordingResolver(inner: pipeline)

        _ = await makeRunner(identityResolver: observed).runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["restore-revision.heic", "restore-revision.mov"])
        let descriptors = observed.descriptors
        XCTAssertEqual(descriptors.count, 2, "the real pipeline must resolve both compound resources")
        XCTAssertEqual(
            descriptors.map(\.backupRevision), [entry.revision, entry.revision],
            "a restored secondary must use the same exact queue revision as its primary")
        XCTAssertEqual(uploader.requests.last?.mainPhotoUID, testUID("restore-revision.heic"))
    }

    func testSeriesUploadsMembersAsRelatedPhotosWithTheBurstsTag() async throws {
        let entry = seedEntry("IMG_0001.HEIC")
        resolver.setBurstMembers(["IMG_0002.HEIC", "IMG_0003.HEIC"], for: entry.source.identifier)
        let tagAdder = SpyTagAdder()

        let progress = await makeRunner(tagAdder: tagAdder).runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_0001.HEIC", "IMG_0002.HEIC", "IMG_0003.HEIC"])
        XCTAssertEqual(
            uploader.requests.map(\.tags),
            Array(repeating: [PhotoTag.bursts.rawValue], count: 3),
            "the main photo and every member carry Proton's bursts tag at creation")
        XCTAssertEqual(
            uploader.requests.map(\.mainPhotoUID),
            [nil, testUID("IMG_0001.HEIC"), testUID("IMG_0001.HEIC")],
            "every member is a related photo of the freshly uploaded main photo")
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1, "a series is ONE user-facing item")
        XCTAssertTrue(tagAdder.calls.isEmpty, "a main photo that uploads now is tagged at creation, not afterwards")
    }

    func testSeriesMigrationUploadsOnlyMissingMembersAndTagsTheExistingMainPhoto() async throws {
        // Build 77 state: the representative photo is already uploaded as a plain, untagged photo.
        let entry = seedEntry("IMG_0001.HEIC")
        _ = await makeRunner().runUntilDrained()
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_0001.HEIC"])
        XCTAssertEqual(uploader.requests.first?.tags, [])

        // The fixed planner now reports the members, so the same main photo is queued under its series revision.
        resolver.setBurstMembers(["IMG_0002.HEIC", "IMG_0003.HEIC"], for: entry.source.identifier)
        let reopened = seedEntry("IMG_0001.HEIC", revisionOffset: 1)
        let tagAdder = SpyTagAdder()
        _ = await makeRunner(tagAdder: tagAdder).runUntilDrained()

        XCTAssertEqual(
            uploader.requests.map(\.name), ["IMG_0001.HEIC", "IMG_0002.HEIC", "IMG_0003.HEIC"],
            "the representative photo must never upload a second time")
        let members = uploader.requests.dropFirst()
        XCTAssertTrue(members.allSatisfy { $0.mainPhotoUID?.nodeID == testUID("IMG_0001.HEIC").nodeID })
        XCTAssertTrue(members.allSatisfy { $0.tags == [PhotoTag.bursts.rawValue] })
        XCTAssertEqual(tagAdder.calls.map(\.tags), [[PhotoTag.bursts.rawValue]])
        XCTAssertEqual(tagAdder.calls.first?.uid.nodeID, testUID("IMG_0001.HEIC").nodeID)
        XCTAssertEqual(state(of: reopened), .alreadyBackedUp)
    }

    func testSeriesMigrationStaysPendingWhenTheExistingMainPhotoCannotBeTagged() async throws {
        let entry = seedEntry("IMG_0001.HEIC")
        _ = await makeRunner().runUntilDrained()
        resolver.setBurstMembers(["IMG_0002.HEIC"], for: entry.source.identifier)
        let reopened = seedEntry("IMG_0001.HEIC", revisionOffset: 1)

        _ = await makeRunner(tagAdder: SpyTagAdder(failing: true)).runUntilDrained()

        XCTAssertNotEqual(
            state(of: reopened)?.isTerminalSuccess, true,
            "an untagged main photo would still show as a normal photo, so the series is not backed up yet")
    }

    func testSeriesMigrationRelatesAPickThatAnEarlierBuildUploadedStandalone() async throws {
        // An earlier build uploaded the user's pick as a standalone photo. Its bytes are an active remote photo.
        let entry = seedEntry("IMG_0001.HEIC")
        resolver.setBurstMembers(["IMG_0002.HEIC", "IMG_0003.HEIC"], for: entry.source.identifier)
        let pickContentHash = expectedContentHash(path: "/backup/IMG_0001.HEIC#IMG_0002.HEIC")
        checker.remoteItemsByNameHash["nh(IMG_0002.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_0002.HEIC)",
                contentHash: pickContentHash,
                linkState: .active,
                linkID: "standalone-pick"
            )
        ]

        _ = await makeRunner(tagAdder: SpyTagAdder()).runUntilDrained()

        XCTAssertEqual(
            uploader.requests.map(\.name), ["IMG_0001.HEIC", "IMG_0002.HEIC", "IMG_0003.HEIC"],
            "an active standalone photo is not a related photo, so the pick uploads into the series")
        XCTAssertEqual(
            uploader.requests.dropFirst().map(\.mainPhotoUID),
            [testUID("IMG_0001.HEIC"), testUID("IMG_0001.HEIC")])
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testSeriesMemberThatIsAlreadyARelatedPhotoOfTheMainPhotoNeverUploadsAgain() async throws {
        // Another device, or this one before its manifest was lost, uploaded the member into the series.
        let entry = seedEntry("IMG_0001.HEIC")
        resolver.setBurstMembers(["IMG_0002.HEIC", "IMG_0003.HEIC"], for: entry.source.identifier)
        checker.remoteItemsByNameHash["nh(IMG_0002.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_0002.HEIC)",
                contentHash: expectedContentHash(path: "/backup/IMG_0001.HEIC#IMG_0002.HEIC"),
                linkState: .active,
                linkID: "related-member"
            )
        ]
        checker.relatedLinkIDsByMainLinkID[testUID("IMG_0001.HEIC").nodeID] = ["related-member"]

        _ = await makeRunner(tagAdder: SpyTagAdder()).runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_0001.HEIC", "IMG_0003.HEIC"])
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testASeriesThatLosesAMemberIsQueuedOnceMoreAndUploadsNothing() async throws {
        // An earlier plan carried a photo that Photos shows on its own (IMG_0002) as a member (#1625).
        let entry = seedEntry("IMG_0001.HEIC")
        resolver.setBurstMembers(["IMG_0002.HEIC", "IMG_0003.HEIC"], for: entry.source.identifier)
        _ = await makeRunner(tagAdder: SpyTagAdder()).runUntilDrained()
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_0001.HEIC", "IMG_0002.HEIC", "IMG_0003.HEIC"])
        XCTAssertEqual(state(of: entry), .completed)

        // The main is read again without that photo, so IMG_0003 moves from ordinal 1 to ordinal 0, and its saved
        // row names another file. Proton lists IMG_0003 as a related photo of the main.
        let member = testUID("IMG_0003.HEIC").nodeID
        checker.remoteItemsByNameHash["nh(IMG_0003.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_0003.HEIC)",
                contentHash: expectedContentHash(path: "/backup/IMG_0001.HEIC#IMG_0003.HEIC"),
                linkState: .active,
                linkID: member
            )
        ]
        checker.relatedLinkIDsByMainLinkID[testUID("IMG_0001.HEIC").nodeID] = [member]
        resolver.setBurstMembers(["IMG_0003.HEIC"], for: entry.source.identifier)
        let replanned = seedEntry("IMG_0001.HEIC", revisionOffset: 1)
        _ = await makeRunner(tagAdder: SpyTagAdder()).runUntilDrained()

        XCTAssertEqual(uploader.requests.count, 3, "the main and its remaining member upload nothing again")
        XCTAssertEqual(state(of: replanned)?.isTerminalSuccess, true)
    }

    func testRemotelyTrashedSeriesMemberSkipsOnlyThatMember() async throws {
        let entry = seedEntry("IMG_0001.HEIC")
        resolver.setBurstMembers(["IMG_0002.HEIC", "IMG_0003.HEIC"], for: entry.source.identifier)
        checker.remoteItemsByNameHash["nh(IMG_0002.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_0002.HEIC)",
                contentHash: expectedContentHash(path: "/backup/IMG_0001.HEIC#IMG_0002.HEIC"),
                linkState: .trashed,
                linkID: "trashed-pick"
            )
        ]

        let progress = await makeRunner(tagAdder: SpyTagAdder()).runUntilDrained()

        XCTAssertEqual(
            uploader.requests.map(\.name), ["IMG_0001.HEIC", "IMG_0003.HEIC"],
            "the deleted photo stays deleted, and the other member still uploads")
        XCTAssertEqual(uploader.requests.last?.mainPhotoUID, testUID("IMG_0001.HEIC"))
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.uploaded, 1)
    }

    func testPhotoMetadataFlowsToPrimaryAndSecondaryUploads() async throws {
        let entry = seedEntry("metadata.heic")
        let metadata = PhotoUploadAdditionalMetadata(name: "Media", utf8JsonValue: Data(#"{"Width":4032}"#.utf8))
        resolver.setSecondaries(["metadata.mov"], for: entry.source.identifier)
        resolver.setAdditionalMetadata([metadata], for: entry.source.identifier)

        let runner = makeRunner()
        _ = await runner.runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.additionalMetadata), [[metadata], [metadata]])
    }

    private func seedRealImageEntry(model: String?, truncated: Bool = false) throws -> UploadBackupSyncQueueEntry {
        let url = tempDir.appendingPathComponent("camera-\(UUID().uuidString).jpg")
        try CameraDeviceFixtures.write(to: url, model: model)
        if truncated { try Data(contentsOf: url).prefix(12).write(to: url) }
        let entry = UploadBackupSyncQueueEntry(
            source: .file(url),
            revision: UploadBackupRevision(date: resolver.defaultModified),
            originalFilename: url.lastPathComponent,
            byteCount: 4,
            state: .discovered,
            updatedAt: clock.now.addingTimeInterval(-60)
        )
        queueStore.upsert(entry)
        return entry
    }

    func testTheCameraModelOfTheStagedFileFillsTheMissingDeviceOnEveryUpload() async throws {
        let entry = try seedRealImageEntry(model: "TESTCAM")
        let media = PhotoUploadAdditionalMetadata(name: "Media", utf8JsonValue: Data(#"{"Width":4032}"#.utf8))
        let camera = PhotoUploadAdditionalMetadata(
            name: "Camera", utf8JsonValue: Data(#"{"CaptureTime":"2026-07-05T10:00:00.000Z"}"#.utf8))
        resolver.setAdditionalMetadata([camera, media], for: entry.source.identifier)
        resolver.setSecondaries(["clip.mov"], for: entry.source.identifier)
        // The motion clip is a video by its media type, whatever its bytes hold: it is not read.
        try CameraDeviceFixtures.write(
            to: URL(fileURLWithPath: entry.source.identifier + "#clip.mov"), model: "CLIPCAM")

        _ = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        let primary = try XCTUnwrap(uploader.requests.first { $0.mainPhotoUID == nil })
        XCTAssertEqual(primary.additionalMetadata.map(\.name), ["Camera", "Media"])
        let sent = try JSONDecoder().decode(
            PhotoUploadMetadataEncoder.Camera.self, from: primary.additionalMetadata[0].utf8JsonValue)
        XCTAssertEqual(sent.device, "TESTCAM")
        XCTAssertEqual(sent.captureTime, "2026-07-05T10:00:00.000Z")
        let secondary = try XCTUnwrap(uploader.requests.first { $0.mainPhotoUID != nil })
        XCTAssertEqual(secondary.additionalMetadata, [camera, media], "a video uploads with its metadata as before")
    }

    func testTheCameraModelAlsoFillsTheDeviceOfAnImageThatUploadsNextToThePrimary() async throws {
        let entry = try seedRealImageEntry(model: "MAINCAM")
        resolver.setBurstMembers(["burst.jpg"], for: entry.source.identifier)
        try CameraDeviceFixtures.write(
            to: URL(fileURLWithPath: entry.source.identifier + "#burst.jpg"), model: "BURSTCAM")

        _ = await makeRunner().runUntilDrained()

        func device(of request: PhotoUploadRequest) throws -> String? {
            let section = try XCTUnwrap(request.additionalMetadata.first { $0.name == "Camera" })
            return try JSONDecoder().decode(PhotoUploadMetadataEncoder.Camera.self, from: section.utf8JsonValue).device
        }
        XCTAssertEqual(try device(of: XCTUnwrap(uploader.requests.first { $0.mainPhotoUID == nil })), "MAINCAM")
        XCTAssertEqual(try device(of: XCTUnwrap(uploader.requests.first { $0.mainPhotoUID != nil })), "BURSTCAM")
    }

    func testADeviceFromThePhotoLibraryIsNeverReplacedByTheFile() async throws {
        let entry = try seedRealImageEntry(model: "FILECAM")
        let camera = PhotoUploadAdditionalMetadata(name: "Camera", utf8JsonValue: Data(#"{"Device":"Library"}"#.utf8))
        resolver.setAdditionalMetadata([camera], for: entry.source.identifier)

        _ = await makeRunner().runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.additionalMetadata), [[camera]])
    }

    func testABackupNeverFailsBecauseTheFileHasNoReadableMetadata() async throws {
        let withoutModel = try seedRealImageEntry(model: nil)
        let truncated = try seedRealImageEntry(model: "TESTCAM", truncated: true)

        _ = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: withoutModel), .completed)
        XCTAssertEqual(state(of: truncated), .completed)
        XCTAssertEqual(uploader.requests.count, 2)
        XCTAssertTrue(uploader.requests.allSatisfy { $0.additionalMetadata.isEmpty })
    }

    private func trashedPairedVideo() -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: "nh(live.mov)",
            contentHash: expectedContentHash(path: "/backup/live.heic#live.mov"),
            linkState: .trashed,
            linkID: "trashed-paired"
        )
    }

    func testATrashedFileOfAnotherPhotoLetsTheLivePhotoBackUp() async throws {
        // The trashed file has the video's name and bytes but belongs to another photo entry, for example a video
        // that was once uploaded on its own. The person did not delete this Live Photo.
        let entry = seedEntry("live.heic")
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        checker.remoteItemsByNameHash["nh(live.mov)"] = [trashedPairedVideo()]

        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic", "live.mov"])
        XCTAssertEqual(uploader.requests.last?.mainPhotoUID, testUID("live.heic"))
        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(progress.backedUp, 1)
    }

    func testATrashedCopyOfTheSameLivePhotoStaysTheDeletionByThePerson() async throws {
        // The Live Photo's main photo is already in Proton; the person trashed its video there on its own.
        let entry = seedEntry("live.heic")
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        checker.remoteItemsByNameHash["nh(live.heic)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(live.heic)", contentHash: expectedContentHash(path: "/backup/live.heic"),
                linkState: .active, linkID: "existing-main")
        ]
        checker.remoteItemsByNameHash["nh(live.mov)"] = [trashedPairedVideo()]
        checker.relatedLinkIDsByMainLinkID["existing-main"] = ["trashed-paired"]

        let progress = await makeRunner().runUntilDrained()

        XCTAssertTrue(uploader.requests.isEmpty, "nothing uploads")
        XCTAssertEqual(state(of: entry), .skippedRemoteDeletion)
        XCTAssertEqual(progress.backedUp, 0)
        XCTAssertNil(
            stateStore.record(
                for: entry.source,
                revision: UploadBackupRevision(date: resolver.defaultModified)
            ))
    }

    /// A foreign draft blocks the name, and the content lookup of the check times out. The photo waits like after any
    /// passing network failure, without an attempt; it is not parked as blocked by the draft (#877).
    func testATimeoutWhileADraftBlocksTheNameSpendsNoAttempt() async throws {
        let entry = seedEntry("drafted.jpg")
        let hashes = expectedHashes(id: "drafted.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: "other-content", linkState: .draft, linkID: "foreign-draft",
                clientUID: "other-client")
        ]
        checker.contentFindError = UploadError.transport(code: NSURLErrorTimedOut, message: "timed out")

        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)

        let row = try XCTUnwrap(queueStore.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(row.attempts, 0, "a passing network failure spends no attempt")
        XCTAssertNotEqual(row.state, .blockedByDraft)
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.kind, .network)
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    /// The person trashed a Live Photo's video in Proton, and the trash was emptied later. The photo stays deleted in
    /// Proton like while its video was in the trash: nothing uploads and it does not end as a failure (#984).
    func testALivePhotoWhoseTrashedVideoIsEmptiedStaysDeletedInProton() async throws {
        uploader = MockUploader(workDuration: .zero, deliverProgress: false)
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "/backup/live.heic")
        let entry = seedEntry("live.heic", source: source)
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        checker.remoteItemsByNameHash["nh(live.heic)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(live.heic)", contentHash: expectedContentHash(path: "/backup/live.heic"),
                linkState: .active, linkID: "existing-main")
        ]
        checker.remoteItemsByNameHash["nh(live.mov)"] = [trashedPairedVideo()]
        checker.relatedLinkIDsByMainLinkID["existing-main"] = ["trashed-paired"]
        _ = await makeRunner().runUntilDrained()
        XCTAssertEqual(state(of: entry), .skippedRemoteDeletion)

        checker.remoteItemsByNameHash["nh(live.mov)"] = []
        checker.relatedLinkIDsByMainLinkID["existing-main"] = []
        clock.advance(by: 60)
        _ = seedEntry("live.heic", ageSeconds: 0, source: source)  // A rescan checks the photo again.
        let progress = await makeRunner().runUntilDrained()

        XCTAssertTrue(uploader.requests.isEmpty, "nothing uploads")
        XCTAssertEqual(state(of: entry), .skippedRemoteDeletion)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(progress.needsAttention, 0)

        let consented = seedEntry("live.heic", ageSeconds: 0, source: source)
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: tempDir))
        try journal.backUpAgain(revision: consented.revision, for: consented.source)
        checker.deletionMetadata = UploadLinkStateSnapshot(states: [:], complete: true)
        let pipeline = UploadDedupePipeline(
            store: identityStore, hasher: hasher, checker: checker, replacementJournal: journal,
            now: { [clock] in clock!.now })
        let replacement = EditedPhotoReplacement(
            remote: FakeEditReplacementRemote(), albums: FakeAlbumCarryOver(), relations: checker,
            identities: identityStore, journal: journal)
        _ = await makeRunner(identityResolver: pipeline, editReplacement: replacement).runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["live.mov"])
        XCTAssertEqual(uploader.requests.last?.mainPhotoUID?.nodeID, "existing-main")
        XCTAssertEqual(state(of: consented), .alreadyBackedUp)
        XCTAssertNil(journal.entry(for: consented.source).backUpAgainRevision)
    }

    func testBackUpAgainWaitsForTheRoleOfAnotherMatchingTrashedVideo() async throws {
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "/backup/live.heic")
        let entry = seedEntry("live.heic", source: source)
        resolver.setSecondaries(["live.mov"], for: source.identifier)
        checker.remoteItemsByNameHash["nh(live.heic)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(live.heic)", contentHash: expectedContentHash(path: "/backup/live.heic"),
                linkState: .active, linkID: "existing-main")
        ]
        checker.remoteItemsByNameHash["nh(live.mov)"] = [trashedPairedVideo()]
        checker.relatedLinkIDsByMainLinkID["existing-main"] = ["trashed-paired"]
        _ = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(state(of: entry), .skippedRemoteDeletion)

        clock.advance(by: 60)
        let consented = seedEntry("live.heic", ageSeconds: 0, source: source)
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: tempDir))
        try journal.backUpAgain(revision: consented.revision, for: source)
        checker.deletionMetadata = UploadLinkStateSnapshot(states: [:], complete: true)
        checker.relatedLinkIDsByMainLinkID["existing-main"] = []
        checker.remoteItemsByNameHash["nh(live.mov)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(live.mov)", contentHash: expectedContentHash(path: "/backup/live.heic#live.mov"),
                linkState: .trashed, linkID: "another-trashed-video")
        ]
        checker.linkVisibilityByID["another-trashed-video"] = .init(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1,
            hasExplicitPhotoState: false)
        let pipeline = UploadDedupePipeline(
            store: identityStore, hasher: hasher, checker: checker, replacementJournal: journal,
            now: { [clock] in clock!.now })
        let replacement = EditedPhotoReplacement(
            remote: FakeEditReplacementRemote(), albums: FakeAlbumCarryOver(), relations: checker,
            identities: identityStore, journal: journal)

        let progress = await makeRunner(identityResolver: pipeline, editReplacement: replacement)
            .runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(progress.backedUp, 0)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(journal.entry(for: source).backUpAgainRevision, consented.revision)
    }

    /// The person trashed one photo of a series in Proton, and the trash was emptied later. A later version of the
    /// series does not upload that photo again and does not end as a failure (#984).
    func testASeriesPhotoWhoseTrashIsEmptiedIsNotUploadedAgain() async throws {
        let entry = seedEntry("IMG_0001.HEIC")
        resolver.setBurstMembers(["IMG_0002.HEIC", "IMG_0003.HEIC"], for: entry.source.identifier)
        checker.remoteItemsByNameHash["nh(IMG_0002.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_0002.HEIC)",
                contentHash: expectedContentHash(path: "/backup/IMG_0001.HEIC#IMG_0002.HEIC"),
                linkState: .trashed,
                linkID: "trashed-pick"
            )
        ]
        _ = await makeRunner(tagAdder: SpyTagAdder()).runUntilDrained()
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_0001.HEIC", "IMG_0003.HEIC"])

        checker.remoteItemsByNameHash["nh(IMG_0002.HEIC)"] = []
        clock.advance(by: 60)
        let later = seedEntry("IMG_0001.HEIC", ageSeconds: 0, revisionOffset: 1)
        let progress = await makeRunner(tagAdder: SpyTagAdder()).runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_0001.HEIC", "IMG_0003.HEIC"], "nothing uploads again")
        XCTAssertNotNil(state(of: later))
        XCTAssertEqual(state(of: later)?.isTerminalSuccess, true)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(progress.needsAttention, 0)
    }

    func testDraftSecondaryParksLivePhotoInsteadOfClaimingSuccess() async throws {
        let entry = seedEntry("live.heic")
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        checker.remoteItemsByNameHash["nh(live.mov)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(live.mov)",
                contentHash: nil,
                linkState: .draft,
                linkID: "draft-paired"
            )
        ]

        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic"])
        XCTAssertEqual(state(of: entry), .blockedByDraft)
        XCTAssertEqual(progress.backedUp, 0)
        XCTAssertEqual(progress.blocked, 1)
    }

    func testDraftSecondaryRespectsPrimaryDeletedAfterSuccessfulUpload() async throws {
        let entry = seedEntry("edited.jpg")
        resolver.setSecondaries(["Adjustments.plist"], for: entry.source.identifier)
        let pipeline = makePipeline()
        let primaryDescriptor = UploadResourceDescriptor(
            source: entry.source,
            fileURL: URL(fileURLWithPath: entry.source.identifier),
            filename: entry.originalFilename,
            fileSize: entry.byteCount ?? 1,
            modificationDate: resolver.defaultModified
        )
        let uploaded = try await pipeline.resolve(primaryDescriptor)
        try await pipeline.recordUploaded(
            primaryDescriptor,
            identity: uploaded.identity,
            remoteVolumeID: "vol",
            remoteLinkID: "uploaded-primary"
        )
        checker.remoteItemsByNameHash[uploaded.identity.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: uploaded.identity.nameHash,
                contentHash: uploaded.identity.contentHash,
                linkState: .trashed,
                linkID: "uploaded-primary"
            )
        ]
        checker.remoteItemsByNameHash["nh(Adjustments.plist)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(Adjustments.plist)",
                contentHash: nil,
                linkState: .draft,
                linkID: "unfinished-adjustment"
            )
        ]

        let progress = await makeRunner(identityResolver: pipeline).runUntilDrained()

        XCTAssertEqual(state(of: entry), .skippedRemoteDeletion)
        XCTAssertEqual(progress.skippedRemoteDeletions, 1)
        XCTAssertEqual(progress.needsAttention, 0)
        XCTAssertTrue(uploader.requests.isEmpty, "a deliberately trashed primary must never be recreated")
        XCTAssertNil(stateStore.record(for: entry.source, revision: entry.revision))
    }

    func testPairedVideoFailureRetriesWithoutReuploadingPrimary() async throws {
        let entry = seedEntry("live.heic")
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        let flaky = MockUploader(
            workDuration: .milliseconds(1),
            deliverProgress: false,
            transientFailures: ["live.mov": 1]
        )

        let runner = makeRunner(uploader: flaky)
        let progress = await runner.runUntilDrained()

        // The retry pass resolves the primary via the manifest, so the compound settles as
        // alreadyBackedUp - either success state is honest; what matters is the byte counts.
        XCTAssertEqual(state(of: entry)?.isTerminalSuccess, true)
        XCTAssertEqual(
            flaky.requests.filter { $0.name == "live.heic" }.count, 1,
            "the primary must never re-upload when only its paired video failed")
        XCTAssertEqual(
            flaky.requests.filter { $0.name == "live.mov" }.count, 2,
            "the paired video retries after its transient failure")
        // The retried paired video references the primary via its manifest link (no volume known
        // from a skip row - the transport resolves the photos volume for it).
        let retriedPaired = try XCTUnwrap(flaky.requests.last)
        XCTAssertEqual(retriedPaired.mainPhotoUID?.nodeID, testUID("live.heic").nodeID)
        XCTAssertEqual(progress.backedUp, 1)
    }

    func testSecondaryNetworkTimeoutNeverParksCompoundOrReuploadsPrimary() async throws {
        let entry = seedEntry("network-live.heic")
        resolver.setSecondaries(["network-live.mov"], for: entry.source.identifier)
        let flaky = MockUploader(
            workDuration: .milliseconds(1),
            deliverProgress: false,
            networkFailures: ["network-live.mov": 6]
        )

        let progress = await makeRunner(uploader: flaky).runUntilDrained()

        XCTAssertEqual(state(of: entry)?.isTerminalSuccess, true)
        XCTAssertEqual(progress.failed, 0, "a secondary timeout is environmental, never a permanent item failure")
        XCTAssertEqual(flaky.requests.filter { $0.name == "network-live.heic" }.count, 1)
        XCTAssertEqual(flaky.requests.filter { $0.name == "network-live.mov" }.count, 7)
        XCTAssertEqual(
            try queueStore.entry(for: entry.source, revision: entry.revision)?.attempts, 0,
            "transient network retries must not burn the compound retry budget")
        XCTAssertEqual(
            clock.sleeps.filter { $0 >= 1 }, [1, 2, 4, 8, 16, 32],
            "network retries must not hot-loop at the first-delay interval")
    }

    func testLargeTransferPublishesEphemeralByteLivenessWithoutChangingDurableCount() async throws {
        let entry = seedEntry("large.mov")
        let recorder = BackupProgressRecorder()
        let runner = makeRunner(uploader: MockUploader(deliverProgress: true))
        await runner.setOnProgress { recorder.append($0) }

        let final = await runner.runUntilDrained()
        let active = recorder.snapshots.compactMap(\.activeTransfer)

        XCTAssertTrue(active.contains { ($0.fraction ?? 0) > 0 && $0.completedBytes > 0 })
        XCTAssertTrue(active.allSatisfy { $0.completedItemEquivalents < 1 })
        XCTAssertEqual(final.backedUp, 1)
        XCTAssertNil(final.activeTransfer, "ephemeral byte state must disappear when the item settles")
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testSentByteCounterNeverDropsWhenAnItemEnds() async throws {
        for name in ["first.mov", "second.mov", "third.mov"] { _ = seedEntry(name) }
        let recorder = BackupProgressRecorder()
        let runner = makeRunner(uploader: MockUploader(deliverProgress: true))
        await runner.setOnProgress { recorder.append($0) }

        _ = await runner.runUntilDrained()
        let snapshots = recorder.snapshots
        let counters = snapshots.map(\.transferredByteCount)

        XCTAssertEqual(counters, counters.sorted(), "the counter only grows, also when an item leaves the active set")
        let sums = snapshots.map { $0.activeTransfer?.completedBytes ?? 0 }
        XCTAssertTrue(
            zip(sums, sums.dropFirst()).contains { $0 > $1 },
            "the fixture must contain a moment where the active sum drops: an item ended")
        let finalCount = try XCTUnwrap(counters.last)
        XCTAssertGreaterThan(finalCount, 0)
        XCTAssertGreaterThanOrEqual(
            finalCount, sums.max() ?? 0,
            "everything that moved while items were active is still counted after they ended")
    }

    func testPreparationAndUploadProgressHandoffIsMonotonicAndNeverDoubleCountsTerminalItem() async throws {
        let entry = seedEntry("prepared.mov")
        resolver.setDeferredMaterialization(for: entry.source.identifier)
        resolver.setPreparationProgress(for: entry.source.identifier)
        let recorder = BackupProgressRecorder()
        let runner = makeRunner(uploader: MockUploader(deliverProgress: true))
        await runner.setOnProgress { recorder.append($0) }

        let final = await runner.runUntilDrained()
        // Let already-enqueued, generation-guarded progress callbacks reach the actor. None may
        // resurrect execution state after the item has settled.
        resolver.emitCapturedPreparationProgress(
            for: entry.source.identifier,
            .init(phase: .materializing, fraction: 1)
        )
        for _ in 0..<5 { await Task.yield() }
        let afterLateCallbacks = await runner.currentProgress()
        let snapshots = recorder.snapshots.filter { $0.total > 0 }
        let execution = snapshots.map { Double($0.settled) + $0.activeExecutionItemEquivalents }

        XCTAssertTrue(
            snapshots.contains {
                $0.activeTransfer == nil && $0.activeExecutionItemEquivalents > 0
            }, "identity work must advance background liveness before upload bytes exist")
        XCTAssertTrue(
            snapshots.contains {
                $0.activeTransfer == nil && $0.activeExecutionItemEquivalents > 0.45
            }, "deferred PhotoKit materialization must remain visible before SDK upload starts")
        XCTAssertTrue(
            snapshots.contains {
                $0.activeTransfer != nil && $0.activeExecutionItemEquivalents > 0.70
            }, "upload progress must continue forward from the preparation floor")
        XCTAssertTrue(
            zip(execution, execution.dropFirst()).allSatisfy { $0 <= $1 },
            "stage and terminal handoffs must never move execution backwards")
        XCTAssertTrue(
            execution.allSatisfy { $0 <= 1 },
            "an active fraction and the same terminal item must never be counted together")
        XCTAssertEqual(final.backedUp, 1)
        XCTAssertEqual(final.activeExecutionItemEquivalents, 0)
        XCTAssertEqual(afterLateCallbacks.activeExecutionItemEquivalents, 0)
    }

    func testUploadProgressGateKeepsPhaseEdgesAndTerminalHighWaterMark() {
        let forwarded = UploadProgressRecorder()
        let gate = BackupUploadCallbackGate { forwarded.append($0) }

        gate.publish(.init(phase: .preparing))
        gate.publish(.init(phase: .preparing))
        gate.publish(.init(phase: .hashing))
        gate.publish(.init(phase: .hashing))
        gate.publish(.init(phase: .uploading, fraction: 0.001))
        gate.publish(.init(phase: .uploading, fraction: 0.009))
        gate.publish(.init(phase: .uploading, fraction: 0.01))
        gate.publish(.init(phase: .uploading, fraction: 0.50))
        gate.publish(.init(phase: .uploading, fraction: 0.40))
        gate.publish(.init(phase: .uploading, fraction: 1.0))
        // A phase callback after bytes must not reset the upload high-water mark.
        gate.publish(.init(phase: .preparing))
        gate.publish(.init(phase: .uploading, fraction: 0.10))

        XCTAssertEqual(
            forwarded.snapshots,
            [
                .init(phase: .preparing),
                .init(phase: .hashing),
                .init(phase: .uploading, fraction: 0.001),
                .init(phase: .uploading, fraction: 0.01),
                .init(phase: .uploading, fraction: 0.50),
                .init(phase: .uploading, fraction: 1.0),
                .init(phase: .preparing),
            ]
        )
    }

    func testUploadConcurrencyRespectsThrottleLimit() async throws {
        for index in 0..<8 { _ = seedEntry("file-\(index).jpg") }
        let slowUploader = MockUploader(workDuration: .milliseconds(30), deliverProgress: false)

        let runner = makeRunner(uploader: slowUploader, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let progress = await runner.runUntilDrained()

        XCTAssertEqual(progress.uploaded, 8)
        XCTAssertLessThanOrEqual(slowUploader.peakConcurrent, 2)
    }

    func testFileChangedAfterScanUploadsCurrentContentAndClosesBothRows() async throws {
        let entry = seedEntry("edited.jpg")
        let newModified = resolver.defaultModified.addingTimeInterval(500)
        resolver.setModified(newModified, for: entry.source.identifier)

        let runner = makeRunner()
        _ = await runner.runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed, "the scanned row must not linger as runnable")
        let driftedRow = try queueStore.entry(for: entry.source, revision: UploadBackupRevision(date: newModified))
        XCTAssertEqual(driftedRow?.state, .completed, "the resolved revision must get its own truthful row")
        let record = stateStore.record(for: entry.source, revision: UploadBackupRevision(date: newModified))
        XCTAssertEqual(record?.isComplete, true, "backed-up proof must be recorded for the revision that was uploaded")
        XCTAssertEqual(uploader.requests.count, 1)
    }
}

/// Records runner events for the pending grid, with the queue state at the moment of each handoff.
final class SpyBackupItemEvents: BackupItemEventSink, @unchecked Sendable {
    enum Event: Equatable {
        case evidence(String)
        case handoff(String, PhotoUID, PendingHandoffKind, queueState: UploadBackupSyncQueueState?)
        case progress(String, Int?)
        case settlement(String)
    }

    private let lock = NSLock()
    private var recorded: [Event] = []
    private let queue: UploadBackupSyncQueueManifestStore
    var excluded: Set<String> = []
    var exclusionsUnknown = false
    var handoffOutcome = PendingHandoffOutcome.recorded
    /// Runs inside the settlement of a committed upload, before its handoff is recorded.
    var beforeHandoff: (@Sendable (UploadSourceIdentity) -> Void)?

    init(queue: UploadBackupSyncQueueManifestStore) {
        self.queue = queue
    }

    var events: [Event] { lock.withLock { recorded } }

    func recordUploadEvidence(source: UploadSourceIdentity, revision: UploadBackupRevision, replaces: [PhotoUID]) {
        lock.withLock { recorded.append(.evidence(source.identifier)) }
    }

    func settleUploadEvidence(
        source: UploadSourceIdentity, revision: UploadBackupRevision, retired: Set<String>
    ) {
        lock.withLock { recorded.append(.settlement(source.identifier)) }
    }

    func recordHandoff(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        remote: PhotoUID,
        kind: PendingHandoffKind
    ) -> PendingHandoffOutcome {
        beforeHandoff?(source)
        let state = queueEntryForTesting(in: queue, source: source, revision: revision)?.state
        lock.withLock { recorded.append(.handoff(source.identifier, remote, kind, queueState: state)) }
        return handoffOutcome
    }

    func recordFoundHandoff(
        source: UploadSourceIdentity, revision: UploadBackupRevision, remote: PhotoUID
    ) -> PendingHandoffOutcome {
        recordFoundHandoff(source: source, revision: revision, remote: remote, kind: .deduplicated)
    }

    func recordFoundHandoff(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        remote: PhotoUID,
        kind: PendingHandoffKind
    ) -> PendingHandoffOutcome {
        recordHandoff(source: source, revision: revision, remote: remote, kind: kind)
    }

    func exclusion(of source: UploadSourceIdentity) -> BackupSourceExclusion? {
        lock.withLock { exclusionsUnknown ? nil : excluded.contains(source.identifier) ? .excluded : .included }
    }

    func reportProgress(source: UploadSourceIdentity, revision: UploadBackupRevision, step: Int?) {
        lock.withLock { recorded.append(.progress(source.identifier, step)) }
    }
}

extension BackupSyncRunnerTests {
    func testUploadRecordsEvidenceThenHandoffBeforeTheRowSettles() async throws {
        let entry = seedEntry("fresh.jpg")
        let events = SpyBackupItemEvents(queue: queueStore)

        _ = await makeRunner(events: events).runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        let recorded = events.events.filter {
            if case .progress = $0 { return false }
            return true
        }
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded.first, .evidence(entry.source.identifier))
        guard case .handoff(let id, let remote, let kind, let queueState) = recorded.last else {
            return XCTFail("expected a handoff after the evidence")
        }
        XCTAssertEqual(id, entry.source.identifier)
        XCTAssertEqual(remote, testUID("fresh.jpg"))
        XCTAssertEqual(kind, .uploaded)
        XCTAssertNotEqual(queueState, .completed, "the handoff must be durable before the row settles")
    }

    func testActiveDuplicateRecordsDeduplicatedHandoffWithoutEvidence() async throws {
        let entry = seedEntry("dup.jpg")
        let hashes = expectedHashes(id: "dup.jpg")
        checker.remoteItemsByNameHash[hashes.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: hashes.nameHash, contentHash: hashes.contentHash, linkState: .active, linkID: "remote-1"
            )
        ]
        let events = SpyBackupItemEvents(queue: queueStore)

        _ = await makeRunner(events: events).runUntilDrained()

        XCTAssertEqual(state(of: entry), .alreadyBackedUp)
        XCTAssertFalse(events.events.contains(.evidence(entry.source.identifier)))
        XCTAssertTrue(
            events.events.contains {
                if case .handoff(_, let remote, .deduplicated, _) = $0 {
                    return remote == PhotoUID(volumeID: "", nodeID: "remote-1")
                }
                return false
            })
    }

    func testExcludedSourceStopsBeforeBytesMoveAndLeavesNoRow() async throws {
        let entry = seedEntry("excluded.jpg")
        let events = SpyBackupItemEvents(queue: queueStore)
        events.excluded = [entry.source.identifier]

        let progress = await makeRunner(events: events).runUntilDrained()

        XCTAssertTrue(uploader.requests.isEmpty, "an excluded photo must never upload")
        XCTAssertNil(state(of: entry), "an exclusion removes the row like a local deletion")
        XCTAssertEqual(progress.total, 0)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertFalse(events.events.contains(.evidence(entry.source.identifier)))
    }

    func testUnknownExclusionsPauseWithoutRemovingWork() async throws {
        let entry = seedEntry("unknown.jpg")
        let events = SpyBackupItemEvents(queue: queueStore)
        events.exclusionsUnknown = true

        _ = await makeRunner(events: events).runUntilDrained()

        XCTAssertTrue(uploader.requests.isEmpty, "no photo may upload while its exclusion cannot be read")
        XCTAssertNotNil(state(of: entry), "an unknown answer must never remove work")
        XCTAssertNotEqual(state(of: entry), .completed)
    }

    func testFailedHandoffKeepsTheRowFromSettling() async throws {
        let entry = seedEntry("unsaved.jpg")
        let events = SpyBackupItemEvents(queue: queueStore)
        events.handoffOutcome = .failed

        _ = await makeRunner(events: events).runUntilDrained()

        XCTAssertNotEqual(state(of: entry), .completed, "the grid needs the handoff before the row settles")
    }

    func testProgressStepsRiseAndEndWhenTheSourceSettles() async throws {
        let progressingUploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: true)
        let entry = seedEntry("progress.jpg")
        let events = SpyBackupItemEvents(queue: queueStore)

        _ = await makeRunner(uploader: progressingUploader, events: events).runUntilDrained()

        let steps = events.events.compactMap { event -> Int?? in
            if case .progress(entry.source.identifier, let step) = event { return step }
            return nil
        }
        XCTAssertEqual(steps.last, .some(nil), "the progress ends when the source settles")
        let values = steps.compactMap { $0 }
        XCTAssertFalse(values.isEmpty)
        XCTAssertEqual(values, values.sorted(), "progress never moves backwards")
        XCTAssertTrue(values.allSatisfy { (0...BackupProgressStep.count).contains($0) })
    }
}

/// Holds the transfers of the named files until each is released; every other transfer takes its scripted
/// duration. Records how many transfers ran at the start of each one, and calls `onStart` when one starts.
final class HeldTransferUploader: PhotoUploading, @unchecked Sendable {
    let capabilities = UploadBackendCapabilities.sdkUploader
    private let inner: MockUploader
    private let durations: [String: Duration]
    private let lock = NSLock()
    private var held: Set<String>
    private var running = 0
    private var _peakConcurrent = 0
    private var _started: [(name: String, running: Int)] = []
    private var _finished: [String] = []
    private var _cancellations = 0
    var onStart: (@Sendable () -> Void)?

    init(
        held: Set<String> = [], durations: [String: Duration] = [:], transientFailures: [String: Int] = [:]
    ) {
        self.held = held
        self.durations = durations
        inner = MockUploader(workDuration: .zero, deliverProgress: false, transientFailures: transientFailures)
    }

    var peakConcurrent: Int { lock.withLock { _peakConcurrent } }
    var started: [String] { lock.withLock { _started.map(\.name) } }
    /// The transfers that ran when `name` started, itself included.
    func runningAtStart(of name: String) -> [Int] {
        lock.withLock { _started.filter { $0.name == name }.map(\.running) }
    }
    var finished: [String] { lock.withLock { _finished } }
    var cancellations: Int { lock.withLock { _cancellations } }

    func release(_ name: String) { lock.withLock { _ = held.remove(name) } }
    func releaseAll() { lock.withLock { held.removeAll() } }

    func upload(
        _ request: PhotoUploadRequest,
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        let onStart = lock.withLock {
            running += 1
            _peakConcurrent = max(_peakConcurrent, running)
            _started.append((request.name, running))
            return self.onStart
        }
        defer { lock.withLock { running -= 1 } }
        onStart?()
        while lock.withLock({ held.contains(request.name) }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: durations[request.name] ?? .zero)
        let uid = try await inner.upload(request, onProgress: onProgress)
        lock.withLock { _finished.append(request.name) }
        return uid
    }

    func cancel(token: UUID) async {
        lock.withLock { _cancellations += 1 }
        await inner.cancel(token: token)
    }
}

/// Two photos upload at once. The photo `failing` fails every attempt with a temporary Proton error, but only after
/// the other photo has started, and the other photo waits until `failing` has failed twice. A free slot therefore
/// claims `failing` again while the other photo still runs. The other photo waits at most for the poll limit, so a
/// runner that never claims `failing` again fails the test instead of holding it.
final class FailingNextToAHeldUpload: PhotoUploading, @unchecked Sendable {
    let capabilities = UploadBackendCapabilities.sdkUploader
    private let failing: String
    private let inner = MockUploader(workDuration: .zero, deliverProgress: false)
    private let bothStarted = UploadTestBarrier(participantCount: 2)
    private let lock = NSLock()
    private var arrived: Set<String> = []
    private var _failures = 0

    init(failing: String) { self.failing = failing }

    /// How often the failing photo failed.
    var failures: Int { lock.withLock { _failures } }

    func upload(
        _ request: PhotoUploadRequest,
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        if lock.withLock({ arrived.insert(request.name).inserted }) { await bothStarted.arriveAndWait() }
        guard request.name == failing else {
            _ = await pollUntil { failures >= 2 }
            return try await inner.upload(request, onProgress: onProgress)
        }
        lock.withLock { _failures += 1 }
        throw UploadError.retryableBackend(code: 503, message: "service unavailable")
    }

    func cancel(token: UUID) async { await inner.cancel(token: token) }
}

/// Forwards to the real pipeline, but holds the manifest record of an upload of the named files until `releaseAll()`.
final class RecordHoldingIdentityResolver: UploadIdentityResolving, @unchecked Sendable {
    private let inner: UploadDedupePipeline
    private let lock = NSLock()
    private var held: Set<String>
    private var holding = 0

    init(inner: UploadDedupePipeline, held: Set<String>) {
        self.inner = inner
        self.held = held
    }

    /// True while a held record waits.
    var holds: Bool { lock.withLock { holding > 0 } }
    func releaseAll() { lock.withLock { held.removeAll() } }
    func remoteIndexPreparationNotNeeded() async { await inner.remoteIndexPreparationNotNeeded() }

    func resolve(_ descriptor: UploadResourceDescriptor) async throws -> UploadPreflightResult {
        try await inner.resolve(descriptor)
    }

    func revalidateKnownRemote(_ descriptor: UploadResourceDescriptor) async throws -> UploadDuplicateDecision? {
        try await inner.revalidateKnownRemote(descriptor)
    }

    func remoteAssetProofs(
        for identities: [UploadBackupExternalIdentity]
    ) async throws -> [UploadBackupExternalIdentity: UploadRemoteAssetIndexRecord] {
        try await inner.remoteAssetProofs(for: identities)
    }

    func prepareRemoteIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws {
        try await inner.prepareRemoteIndex(progress: progress)
    }

    func remoteContentIndexHealth() async throws -> UploadRemoteContentIndexHealth {
        try await inner.remoteContentIndexHealth()
    }

    func prime(_ descriptors: [UploadResourceDescriptor]) async { await inner.prime(descriptors) }

    func recordUploaded(
        _ descriptor: UploadResourceDescriptor, identity: UploadIdentity, remoteVolumeID: String, remoteLinkID: String
    ) async throws {
        if lock.withLock({ held.contains(descriptor.filename) }) {
            lock.withLock { holding += 1 }
            defer { lock.withLock { holding -= 1 } }
            while lock.withLock({ held.contains(descriptor.filename) }) {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        try await inner.recordUploaded(
            descriptor, identity: identity, remoteVolumeID: remoteVolumeID, remoteLinkID: remoteLinkID)
    }

    func invalidateCachedRemoteState() async { await inner.invalidateCachedRemoteState() }
    func remoteMainsChangedHere() async { await inner.remoteMainsChangedHere() }
    func uploadDidFail(_ descriptor: UploadResourceDescriptor) async { await inner.uploadDidFail(descriptor) }

    func remoteCommitNeedsReconciliation(_ descriptor: UploadResourceDescriptor) async {
        await inner.remoteCommitNeedsReconciliation(descriptor)
    }

    func identityRecord(for source: UploadSourceIdentity) async -> UploadIdentityRecord? {
        await inner.identityRecord(for: source)
    }
}

/// The drain starts the next item as soon as one ends, instead of waiting for a whole group (#310).
extension BackupSyncRunnerTests {
    private static let wiFi = LibraryNetworkState(
        path: LibraryNetworkPath(isSatisfied: true, availableInterfaces: [.wifi]))

    func testClaimedRevisionsOfOnePhotoUseOnlyOneUploadSlot() async throws {
        let newer = seedEntry("edited.jpg", ageSeconds: 600, revisionOffset: 2)
        let older = seedEntry("edited.jpg", ageSeconds: 600)
        let others = (0..<4).map { seedEntry("other-\($0).jpg", ageSeconds: 300) }
        let transfers = HeldTransferUploader(held: ["edited.jpg"])
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        let started = await pollUntil { transfers.started.contains("edited.jpg") }
        let olderWasClaimed = state(of: older) == .checking
        let othersFinished = await pollUntil { others.allSatisfy { self.state(of: $0) == .completed } }
        let resolvesWhileHeld = resolver.resolveCount(for: newer.source.identifier)
        let slowStillRunning = !transfers.finished.contains("edited.jpg")
        transfers.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(started)
        XCTAssertTrue(olderWasClaimed, "both revisions came in one claim")
        XCTAssertTrue(othersFinished, "waiting revisions do not occupy the other photo's upload slot")
        XCTAssertTrue(slowStillRunning)
        XCTAssertEqual(resolvesWhileHeld, 1, "the revisions still run in order")
        XCTAssertEqual(transfers.peakConcurrent, 2)
        XCTAssertEqual(transfers.started.filter { $0 == "edited.jpg" }.count, 1)
        XCTAssertEqual(state(of: newer)?.isTerminalSuccess, true)
        XCTAssertEqual(state(of: older)?.isTerminalSuccess, true)
        XCTAssertEqual(progress.backedUp, 6, "the drain settles every claimed revision")
        XCTAssertEqual(queueStore.summary()!.active, 0)
    }

    func testFastItemsKeepTheFreeSlotsBusyWhileASlowItemUploads() async throws {
        let slow = seedEntry("slow.mov", ageSeconds: 600)
        let fast = (0..<6).map { seedEntry("fast-\($0).jpg") }
        let transfers = HeldTransferUploader(held: ["slow.mov"])
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        let fastFinished = await pollUntil { fast.allSatisfy { self.state(of: $0) == .completed } }
        let slowStillRunning = !transfers.finished.contains("slow.mov")
        transfers.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(fastFinished, "the fast photos use the free slot while the video uploads")
        XCTAssertTrue(slowStillRunning)
        XCTAssertEqual(state(of: slow), .completed)
        XCTAssertEqual(progress.uploaded, 7)
        XCTAssertEqual(progress.checking, 0)
        XCTAssertLessThanOrEqual(transfers.peakConcurrent, 2)
    }

    func testNewBatchStartsWhileALongUploadHasNoWaitingRow() async throws {
        try await assertNewWorkStartsWhileALongUploadHasNoWaitingRow(recoveringMissingSources: false)
    }

    func testRecoveredMissingSourceStartsWhileALongUploadHasNoWaitingRow() async throws {
        try await assertNewWorkStartsWhileALongUploadHasNoWaitingRow(recoveringMissingSources: true)
    }

    private func assertNewWorkStartsWhileALongUploadHasNoWaitingRow(recoveringMissingSources: Bool) async throws {
        let slow = seedEntry("slow.mov", ageSeconds: 600)
        let initial = seedEntry("initial.jpg")
        let notifications = BackupEventLog()
        queueStore.setChangeObserver { change in
            if case .enqueued = change { notifications.append("enqueued") }
        }
        let transfers = HeldTransferUploader(held: ["slow.mov"])
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: queueStore, now: { [clock] in clock!.now })
        let pass = Task { await runner.runUntilDrained(mode: .eligibleOnly) }
        let initialFinished = await pollUntil { self.state(of: initial) == .completed }
        XCTAssertTrue(initialFinished)
        // Let the settlement wake finish before inserting work into the otherwise idle queue.
        for _ in 0..<100 { await Task.yield() }

        let source = UploadSourceIdentity.file(URL(fileURLWithPath: "/backup/new.jpg"))
        let revision = UploadBackupRevision(date: resolver.defaultModified)
        let candidate = UploadBackupAssetCandidate(
            snapshot: UploadBackupAssetSnapshot(source: source, revision: revision, resourceCount: 1),
            originalFilename: "new.jpg", byteCount: 4)
        if recoveringMissingSources {
            try await engine.enqueueMissingSources([candidate])
        } else {
            _ = try await engine.enqueueBatch([candidate])
        }
        let newFinished = await pollUntil(timeout: .seconds(2)) {
            queueEntryForTesting(in: self.queueStore, source: source, revision: revision)?.state == .completed
        }
        let slowStillRunning = !transfers.finished.contains("slow.mov")
        let waits = clock.sleeps
        transfers.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(newFinished, "newly queued photos fill the free slot before the long upload ends")
        XCTAssertTrue(slowStillRunning)
        XCTAssertEqual(notifications.events, ["enqueued"], "the existing subscriber still receives one enqueue")
        XCTAssertEqual(waits, [], "queue inserts need no polling timer")
        XCTAssertEqual(transfers.started.filter { $0 == "new.jpg" }.count, 1)
        XCTAssertEqual(state(of: slow), .completed)
        XCTAssertEqual(progress.uploaded, 3)
        XCTAssertLessThanOrEqual(transfers.peakConcurrent, 2)
    }

    func testNewBatchInterruptsTheRetryWaitWhenNoUploadRuns() async throws {
        let delayed = seedEntry("later.jpg", ageSeconds: -60)
        let heldClock = HeldBackupSleepClock(clock: clock)
        let runner = makeRunner(schedulerClock: heldClock)
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: queueStore, now: { [clock] in clock!.now })
        let pass = Task { await runner.runUntilDrained() }
        let waiting = await pollUntil { heldClock.isWaiting }
        XCTAssertTrue(waiting)

        let source = UploadSourceIdentity.file(URL(fileURLWithPath: "/backup/now.jpg"))
        let revision = UploadBackupRevision(date: resolver.defaultModified)
        _ = try await engine.enqueueBatch([
            UploadBackupAssetCandidate(
                snapshot: UploadBackupAssetSnapshot(source: source, revision: revision, resourceCount: 1),
                originalFilename: "now.jpg", byteCount: 4)
        ])
        let newFinished = await pollUntil(timeout: .seconds(2)) {
            queueEntryForTesting(in: self.queueStore, source: source, revision: revision)?.state == .completed
        }
        let delayedStillWaiting = state(of: delayed) == .discovered
        await runner.stop()
        heldClock.releaseAll()
        _ = await pass.value

        XCTAssertTrue(newFinished, "an insert interrupts the retry wait while all upload slots are free")
        XCTAssertTrue(delayedStillWaiting)
    }

    func testCancellationEndsAnIdleRetryWait() async throws {
        _ = seedEntry("later.jpg", ageSeconds: -60)
        let heldClock = HeldBackupSleepClock(clock: clock)
        let runner = makeRunner(schedulerClock: heldClock)
        let finished = BackupEventLog()
        let pass = Task {
            let result = await runner.runUntilDrained()
            finished.append("finished")
            return result
        }
        let waiting = await pollUntil { heldClock.isWaiting }
        XCTAssertTrue(waiting)
        pass.cancel()
        let endedBeforeTheRetry = await pollUntil(timeout: .seconds(2)) { !finished.events.isEmpty }
        heldClock.releaseAll()
        _ = await pass.value

        XCTAssertTrue(endedBeforeTheRetry, "cancellation does not wait for a later retry")
    }

    func testAFailingItemFreesItsSlotAndRetriesAsBefore() async throws {
        let slow = seedEntry("slow.mov", ageSeconds: 600)
        let failing = seedEntry("flaky.jpg", ageSeconds: 300)
        let fast = (0..<3).map { seedEntry("fast-\($0).jpg") }
        let transfers = HeldTransferUploader(held: ["slow.mov"], transientFailures: ["flaky.jpg": 1])
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        let othersFinished = await pollUntil { fast.allSatisfy { self.state(of: $0) == .completed } }
        transfers.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(othersFinished, "a failed item frees its slot for the next one")
        XCTAssertEqual(state(of: failing), .completed, "the retry uploads it")
        XCTAssertEqual(transfers.started.filter { $0 == "flaky.jpg" }.count, 2)
        XCTAssertEqual(state(of: slow), .completed)
        XCTAssertEqual(progress.uploaded, 5)
    }

    /// A free slot retries a failed item when its backoff ends, not only when a long item ends (#350).
    func testAFailedItemRetriesOnTimeWhileASlowItemUploads() async throws {
        let slow = seedEntry("slow.mov", ageSeconds: 600)
        let failing = seedEntry("flaky.jpg", ageSeconds: 300)
        let transfers = HeldTransferUploader(held: ["slow.mov"], transientFailures: ["flaky.jpg": 1])
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        let retriedWhileSlowRuns = await pollUntil { self.state(of: failing) == .completed }
        let slowStillRunning = !transfers.finished.contains("slow.mov")
        let waitsWhileSlowRuns = clock.sleeps
        transfers.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(retriedWhileSlowRuns, "the retry starts when its backoff ends")
        XCTAssertTrue(slowStillRunning)
        XCTAssertEqual(waitsWhileSlowRuns.count, 1, "one timed wake")
        XCTAssertGreaterThanOrEqual(waitsWhileSlowRuns.first ?? 0, 1, "it waits for the whole backoff")
        XCTAssertEqual(transfers.started.filter { $0 == "flaky.jpg" }.count, 2)
        XCTAssertEqual(state(of: slow), .completed)
        XCTAssertEqual(progress.uploaded, 2)
    }

    /// Without a waiting row, the loop wakes only when an item settles: no timer and no extra claim.
    func testNoTimedWakeWhenNoRowWaits() async throws {
        let slow = seedEntry("slow.mov", ageSeconds: 600)
        let fast = seedEntry("fast.jpg")
        let log = BackupEventLog()
        let transfers = HeldTransferUploader(held: ["slow.mov"])
        let runner = makeRunner(
            uploader: transfers, queue: SpyQueueStore(inner: queueStore, log: log),
            throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }
        let claims = { log.events.filter { $0 == "queue.claimRunnable" }.count }

        _ = await pollUntil { self.state(of: fast) == .completed }
        // Give a wrong wake time to claim again.
        let claimedAgain = await pollUntil(timeout: .milliseconds(200)) { claims() > 2 }
        let sleepsWhileSlowRuns = clock.sleeps
        transfers.releaseAll()
        _ = await pass.value

        XCTAssertFalse(claimedAgain, "one claim at the start, one after the photo settles")
        XCTAssertEqual(sleepsWhileSlowRuns, [], "no timer runs while nothing waits")
        XCTAssertEqual(claims(), 3, "the last claim follows the video")
        XCTAssertEqual(state(of: slow), .completed)
    }

    func testNoMoreItemsThanTheLimitAreClaimedAtAnyMoment() async throws {
        var durations: [String: Duration] = ["slow.mov": .milliseconds(120)]
        _ = seedEntry("slow.mov", ageSeconds: 600)
        for index in 0..<20 {
            durations["photo-\(index).jpg"] = .milliseconds(index % 4 * 3)
            _ = seedEntry("photo-\(index).jpg")
        }
        let transfers = HeldTransferUploader(durations: durations)
        let activeRows = ActiveRowSamples()
        transfers.onStart = { [queueStore] in activeRows.append(queueStore!.summary()!.active) }
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 3))

        let progress = await runner.runUntilDrained()

        XCTAssertEqual(progress.uploaded, 21)
        XCTAssertLessThanOrEqual(transfers.peakConcurrent, 3)
        XCTAssertFalse(activeRows.values.isEmpty)
        XCTAssertLessThanOrEqual(activeRows.values.max() ?? 0, 3, "claimed rows never exceed the limit")
    }

    func testALoweredLimitKeepsRunningItemsAndHoldsNewStarts() async throws {
        let held = (0..<6).map { "held-\($0).jpg" }
        for name in held { _ = seedEntry(name, ageSeconds: 600) }
        let later = (0..<3).map { seedEntry("later-\($0).jpg") }
        let throttle = BackupNetworkBox(.unconstrained)
        let transfers = HeldTransferUploader(
            held: Set(held),
            durations: Dictionary(uniqueKeysWithValues: later.map { ($0.originalFilename, Duration.milliseconds(5)) }))
        let runner = makeRunner(
            uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 6),
            throttleInputs: { throttle.current })
        let pass = Task { await runner.runUntilDrained() }

        let allStarted = await pollUntil { transfers.started.count == 6 }
        throttle.set(BackupThrottleInputs(thermalLevel: .critical))
        transfers.release(held[0])
        _ = await pollUntil { transfers.finished.contains(held[0]) }
        // Give a wrongly started item time to appear.
        let startedTooEarly = await pollUntil(timeout: .milliseconds(200)) { transfers.started.count > 6 }
        let cancellationsWhileLowered = transfers.cancellations
        transfers.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(allStarted)
        XCTAssertFalse(startedTooEarly, "no new item starts while more items run than the lowered limit allows")
        XCTAssertEqual(cancellationsWhileLowered, 0, "a lowered limit cancels no running item")
        XCTAssertEqual(progress.uploaded, 9)
        for entry in later {
            XCTAssertEqual(transfers.runningAtStart(of: entry.originalFilename), [1], "one at a time after lowering")
        }
    }

    func testARaisedLimitFillsTheNewSlotsWhileAnItemRuns() async throws {
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical, network: Self.wiFi))
        _ = seedEntry("slow.mov", ageSeconds: 600)
        let fast = (0..<4).map { seedEntry("fast-\($0).jpg") }
        let transfers = HeldTransferUploader(held: ["slow.mov"])
        let runner = makeRunner(
            uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 6),
            throttleInputs: { BackupThrottleInputs(runtime: runtime.snapshot(), usesMobileData: false) },
            runtimeChanges: { runtime.updates() })
        let pass = Task { await runner.runUntilDrained() }

        let slowStarted = await pollUntil { transfers.started.contains("slow.mov") }
        let othersWaited = transfers.started == ["slow.mov"]
        runtime.update { $0.thermalLevel = .nominal }
        let fastFinished = await pollUntil { fast.allSatisfy { self.state(of: $0) == .completed } }
        transfers.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(slowStarted)
        XCTAssertTrue(othersWaited, "the critical limit runs one item")
        XCTAssertTrue(fastFinished, "a raised limit fills the new slots while the video uploads")
        XCTAssertEqual(progress.uploaded, 5)
    }

    /// A revision of a source that runs stays in the queue until that source's item ends; it never runs beside it.
    func testAnotherRevisionOfARunningSourceStaysUnclaimedUntilItEnds() async throws {
        let newer = seedEntry("edited.jpg", ageSeconds: 600, revisionOffset: 2)
        let other = seedEntry("other.jpg", ageSeconds: 300)
        let older = seedEntry("edited.jpg", ageSeconds: 10)
        let transfers = HeldTransferUploader(held: ["edited.jpg"])
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        _ = await pollUntil { self.state(of: other) == .completed }
        let claimedTooEarly = await pollUntil(timeout: .milliseconds(200)) { self.state(of: older) != .discovered }
        let resolvesWhileHeld = resolver.resolveCount(for: newer.source.identifier)
        transfers.releaseAll()
        _ = await pass.value

        XCTAssertFalse(claimedTooEarly, "the free slot does not take a revision of the running source")
        XCTAssertEqual(resolvesWhileHeld, 1, "the second revision starts only after the first ends")
        XCTAssertEqual(transfers.started.filter { $0 == "edited.jpg" }.count, 1, "the same bytes upload once")
        XCTAssertEqual(state(of: newer)?.isTerminalSuccess, true)
        XCTAssertEqual(state(of: older)?.isTerminalSuccess, true)
        XCTAssertEqual(queueStore.summary()!.active, 0)
    }

    /// Between the upload and its manifest record, the row is runnable (`needsRemoteReconciliation`), so a crash
    /// reconciles it. A slot that frees in that moment must not take the same row a second time.
    func testARowThatIsRunnableWhileItsItemRunsIsNotClaimedAgain() async throws {
        let slow = seedEntry("slow.jpg", ageSeconds: 600)
        let fast = (0..<3).map { seedEntry("fast-\($0).jpg") }
        let identities = RecordHoldingIdentityResolver(inner: makePipeline(), held: ["slow.jpg"])
        let runner = makeRunner(identityResolver: identities, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        let recordStarted = await pollUntil { identities.holds }
        let rowDuringTheRecord = state(of: slow)
        _ = await pollUntil { fast.allSatisfy { self.state(of: $0) == .completed } }
        identities.releaseAll()
        let progress = await pass.value

        XCTAssertTrue(recordStarted)
        XCTAssertEqual(rowDuringTheRecord, .needsRemoteReconciliation, "the row is runnable while its item runs")
        XCTAssertEqual(resolver.resolveCount(for: slow.source.identifier), 1, "the running row is never claimed again")
        XCTAssertEqual(uploader.requests.map(\.name).filter { $0 == "slow.jpg" }.count, 1)
        XCTAssertEqual(state(of: slow), .completed)
        XCTAssertEqual(progress.uploaded, 4)
    }

    /// Two revisions of one source in the same claim run one after the other; a cancellation releases the second too.
    func testCancellationAlsoReleasesARevisionThatWaitsForItsSource() async throws {
        let newer = seedEntry("edited.jpg", ageSeconds: 600, revisionOffset: 2)
        let older = seedEntry("edited.jpg", ageSeconds: 600)
        _ = seedEntry("other.jpg", ageSeconds: 300)
        let transfers = HeldTransferUploader(held: ["edited.jpg"])
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        _ = await pollUntil { transfers.started.contains("edited.jpg") }
        let olderWasClaimed = state(of: older) == .checking
        let resolvesWhileHeld = resolver.resolveCount(for: newer.source.identifier)
        pass.cancel()
        _ = await pass.value

        XCTAssertTrue(olderWasClaimed, "both revisions came in one claim")
        XCTAssertEqual(resolvesWhileHeld, 1, "the second revision waits for the first")
        XCTAssertEqual(queueStore.summary()!.active, 0, "every claimed row returns to the queue")
        XCTAssertFalse(state(of: newer)?.isTerminalSuccess ?? true)
        XCTAssertFalse(state(of: older)?.isTerminalSuccess ?? true)
        XCTAssertEqual(try queueStore.entry(for: newer.source, revision: newer.revision)?.attempts, 0)
        XCTAssertEqual(try queueStore.entry(for: older.source, revision: older.revision)?.attempts, 0)
    }

    func testStopWhileItemsFlowRevertsTheRunningItemAndStartsNoNewOne() async throws {
        let slow = seedEntry("slow.mov", ageSeconds: 600)
        let fast = (0..<3).map { seedEntry("fast-\($0).jpg") }
        _ = (0..<3).map { seedEntry("rest-\($0).jpg", ageSeconds: 1) }
        let transfers = HeldTransferUploader(
            held: Set(["slow.mov"] + (0..<3).map { "rest-\($0).jpg" }))
        let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy(baseConcurrency: 2))
        let pass = Task { await runner.runUntilDrained() }

        _ = await pollUntil { fast.allSatisfy { self.state(of: $0) == .completed } }
        _ = await pollUntil { transfers.started.contains("slow.mov") }
        // Every slot now holds a transfer that waits, so nothing else can start before the stop.
        _ = await pollUntil(timeout: .seconds(1)) { transfers.started.count == 5 }
        let startedBeforeStop = transfers.started.count
        await runner.stop()
        let progress = await pass.value

        XCTAssertEqual(transfers.started.count, startedBeforeStop, "no new item starts after the stop")
        XCTAssertEqual(state(of: slow), .queuedForUpload, "the running item returns to the queue")
        XCTAssertEqual(try queueStore.entry(for: slow.source, revision: slow.revision)?.attempts, 0)
        XCTAssertEqual(queueStore.summary()!.active, 0, "no claimed row stays active")
        XCTAssertEqual(progress.checking, 0)
        XCTAssertTrue(transfers.finished.allSatisfy { $0.hasPrefix("fast-") })
        XCTAssertGreaterThanOrEqual(transfers.cancellations, 1)
    }

    /// Total time for a simulated mixed library: one large video and 40 photos with fake transfer durations, at the
    /// default limit. Runs only with `BACKUP_POOL_MEASURE=1` and prints the median of three rounds.
    func testMeasureAMixedLibrary() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BACKUP_POOL_MEASURE"] == "1", "set BACKUP_POOL_MEASURE=1")
        var rounds: [Duration] = []
        for round in 0..<3 {
            var durations: [String: Duration] = ["video-\(round).mov": .milliseconds(1_500)]
            _ = seedEntry("video-\(round).mov", ageSeconds: 600)
            for index in 0..<40 {
                durations["photo-\(round)-\(index).jpg"] = .milliseconds(100)
                _ = seedEntry("photo-\(round)-\(index).jpg")
            }
            let transfers = HeldTransferUploader(durations: durations)
            let runner = makeRunner(uploader: transfers, throttle: BackupThrottlePolicy())
            let start = ContinuousClock.now
            let progress = await runner.runUntilDrained()
            rounds.append(ContinuousClock.now - start)
            XCTAssertEqual(progress.uploaded, 41 * (round + 1))
        }
        let median = rounds.sorted()[1]
        print("[backup-pool-measure] 1 video (1.5 s) + 40 photos (0.1 s), limit 6: median \(median), rounds \(rounds)")
    }
}

private final class ActiveRowSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Int] = []

    var values: [Int] { lock.withLock { samples } }
    func append(_ value: Int) { lock.withLock { samples.append(value) } }
}

/// A drain that waits for Wi-Fi resumes as soon as a runtime change or the "Use Cellular Data" setting allows it, not
/// only after its poll interval (#458). The held clock never ends the poll while an assertion runs.
extension BackupSyncRunnerTests {
    private static let cellular = LibraryNetworkState(
        path: LibraryNetworkPath(
            isSatisfied: true, isExpensive: true, usedInterfaces: [.cellular], availableInterfaces: [.cellular]))
    private static let offline = LibraryNetworkState(path: LibraryNetworkPath(isSatisfied: false))

    private func pausedDrain(
        signals: BackupRuntimeSignalSource
    ) async -> (BackupSyncRunner, HeldBackupSleepClock, Task<BackupSyncProgress, Never>) {
        let heldClock = HeldBackupSleepClock(clock: clock)
        let runner = makeRunner(
            throttleInputs: signals.current, runtimeChanges: signals.updates, schedulerClock: heldClock)
        let pass = Task { await runner.runUntilDrained() }
        let waiting = await pollUntil { heldClock.isWaiting }
        XCTAssertTrue(waiting, "the drain waits for Wi-Fi")
        return (runner, heldClock, pass)
    }

    func testWiFiWakesThePausedDrainBeforeItsPoll() async throws {
        let due = seedEntry("wifi-returns.jpg")
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: Self.cellular))
        let (runner, heldClock, pass) = await pausedDrain(signals: .mobileDataOff(runtime))
        XCTAssertTrue(uploader.requests.isEmpty)

        runtime.update { $0.network = Self.wiFi }
        let uploaded = await pollUntil(timeout: .seconds(2)) { self.state(of: due) == .completed }
        await runner.stop()
        heldClock.releaseAll()
        _ = await pass.value

        XCTAssertTrue(uploaded, "Wi-Fi ends the wait without the poll interval")
        XCTAssertEqual(uploader.requests.count, 1)
    }

    func testProhibitedNetworkChangesKeepThePausedDrainWaiting() async throws {
        let due = seedEntry("still-waiting.jpg")
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: Self.cellular))
        let (runner, heldClock, pass) = await pausedDrain(signals: .mobileDataOff(runtime))

        runtime.update { $0.network = Self.offline }
        runtime.update { $0.network = Self.cellular }
        let uploadedEarly = await pollUntil(timeout: .milliseconds(300)) { !self.uploader.requests.isEmpty }
        let row = try XCTUnwrap(queueStore.entry(for: due.source, revision: due.revision))
        runtime.update { $0.network = Self.wiFi }
        let uploaded = await pollUntil(timeout: .seconds(2)) { self.state(of: due) == .completed }
        await runner.stop()
        heldClock.releaseAll()
        _ = await pass.value

        XCTAssertFalse(uploadedEarly, "offline and cellular data keep the backup waiting")
        XCTAssertEqual(row.state, .discovered)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertTrue(uploaded)
        XCTAssertEqual(uploader.requests.count, 1)
    }

    func testCancellationEndsThePausedWait() async throws {
        _ = seedEntry("cancelled-wait.jpg")
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: Self.cellular))
        let finished = BackupEventLog()
        let heldClock = HeldBackupSleepClock(clock: clock)
        let runner = makeRunner(
            throttleInputs: BackupRuntimeSignalSource.mobileDataOff(runtime).current, schedulerClock: heldClock)
        let pass = Task {
            let result = await runner.runUntilDrained()
            finished.append("finished")
            return result
        }
        let waiting = await pollUntil { heldClock.isWaiting }
        XCTAssertTrue(waiting)

        pass.cancel()
        let ended = await pollUntil(timeout: .seconds(2)) { !finished.events.isEmpty }
        heldClock.releaseAll()
        _ = await pass.value

        XCTAssertTrue(ended, "cancellation does not wait for the poll interval")
        XCTAssertTrue(uploader.requests.isEmpty)
    }

    func testTurningOnMobileDataWakesThePausedDrain() async throws {
        let due = seedEntry("mobile-data-on.jpg")
        let suite = "BackupMobileDataWake-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppSettingsKey.backupUsesMobileData)
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: Self.cellular))
        let (runner, heldClock, pass) = await pausedDrain(signals: .observing(runtime: runtime, defaults: defaults))

        // The settings toggle writes this preference; no runtime change accompanies it.
        defaults.set(true, forKey: AppSettingsKey.backupUsesMobileData)
        let uploaded = await pollUntil(timeout: .seconds(2)) { self.state(of: due) == .completed }
        await runner.stop()
        heldClock.releaseAll()
        _ = await pass.value

        XCTAssertTrue(uploaded, "the setting ends the wait without the poll interval")
        XCTAssertEqual(uploader.requests.map(\.allowsExpensiveNetwork), [true])
    }

    /// Turning "Use Cellular Data" off during an upload on cellular data stops that upload at once. It returns to the
    /// queue without an attempt and waits for Wi-Fi.
    func testTurningOffMobileDataStopsTheRunningCellularUpload() async throws {
        let due = seedEntry("mobile-data-off.jpg")
        let suite = "BackupMobileDataStop-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AppSettingsKey.backupUsesMobileData)
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: Self.cellular))
        let signals = BackupRuntimeSignalSource.observing(runtime: runtime, defaults: defaults)
        let running = RunningUntilCancelledUploader()
        let runner = makeRunner(uploader: running, throttleInputs: signals.current, runtimeChanges: signals.updates)
        let finished = expectation(description: "the pass ends")
        let progressBox = BackupProgressBox()
        let pass = Task {
            progressBox.set(await runner.runUntilDrained(mode: .eligibleOnly))
            finished.fulfill()
        }
        await running.started.wait()

        // The settings toggle writes this preference; no runtime change accompanies it.
        defaults.set(false, forKey: AppSettingsKey.backupUsesMobileData)
        await fulfillment(of: [finished], timeout: 5)
        // Without the reaction the transfer would run on; end it so the failure reports instead of hanging.
        if progressBox.value == nil { await runner.stop() }
        await pass.value

        XCTAssertEqual(running.cancellations, 1, "turning the setting off cancels the cellular transfer")
        XCTAssertEqual(running.requests.map(\.allowsExpensiveNetwork), [true])
        let row = try XCTUnwrap(queueStore.entry(for: due.source, revision: due.revision))
        XCTAssertEqual(row.state, .queuedForUpload)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertNil(BackupIssueRecord.decode(row.lastError))
        let progress = try XCTUnwrap(progressBox.value)
        XCTAssertTrue(progress.isWaitingForWiFi)
        XCTAssertEqual(progress.failed, 0)
        try await runner.checkCancellation()
    }
}

/// Observes the real pipeline's descriptors without replacing any duplicate decision or upload settlement.
private final class RestoreRevisionRecordingResolver: UploadIdentityResolving, @unchecked Sendable {
    let inner: UploadDedupePipeline
    private let lock = NSLock()
    private var recorded: [UploadResourceDescriptor] = []
    var descriptors: [UploadResourceDescriptor] { lock.withLock { recorded } }

    init(inner: UploadDedupePipeline) { self.inner = inner }

    func resolve(_ descriptor: UploadResourceDescriptor) async throws -> UploadPreflightResult {
        lock.withLock { recorded.append(descriptor) }
        return try await inner.resolve(descriptor)
    }

    func prime(_ descriptors: [UploadResourceDescriptor]) async { await inner.prime(descriptors) }
    func recordUploaded(
        _ descriptor: UploadResourceDescriptor, identity: UploadIdentity,
        remoteVolumeID: String, remoteLinkID: String
    ) async throws {
        try await inner.recordUploaded(
            descriptor, identity: identity, remoteVolumeID: remoteVolumeID, remoteLinkID: remoteLinkID)
    }
    func uploadDidFail(_ descriptor: UploadResourceDescriptor) async { await inner.uploadDidFail(descriptor) }
    func identityRecord(for source: UploadSourceIdentity) async -> UploadIdentityRecord? {
        await inner.identityRecord(for: source)
    }
}

// MARK: - #1004 B2: the runner decides only from complete queue reads

extension BackupSyncRunnerTests {
    /// After a transient failure is forgotten, an unknown next date must not certify that no upload work is left.
    func testAnUnknownRunnableDateCannotCertifyNoUploadWorkAfterRecovery() async throws {
        _ = seedEntry("waiting.jpg")
        let store = try XCTUnwrap(queueStore)
        let fault = try SQLiteReadInterrupt(in: store, matching: "SELECT MIN(updated_at) FROM backup_sync_queue")
        defer { fault.stop() }
        let runner = makeRunner()
        let progress = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertTrue(fault.fired)
        XCTAssertFalse(progress.leavesNoUploadWork, "an unknown date proves no empty queue")
        let operational = await runner.isQueueOperational()
        XCTAssertFalse(operational, "the pass that could not read its queue reports it unknown")
    }

    /// An unknown wait date ends the pass as unknown, never as a drained queue that a caller may trust.
    func testAnUnknownWaitDateEndsThePassAsUnknownAfterRecovery() async throws {
        let entry = seedEntry("later.jpg")
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 1, lastError: nil,
                updatedAt: clock.now.addingTimeInterval(600)))
        let store = try XCTUnwrap(queueStore)
        let fault = try SQLiteReadInterrupt(in: store, matching: "SELECT MIN(updated_at) FROM backup_sync_queue")
        defer { fault.stop() }
        let runner = makeRunner()
        _ = await runner.runUntilDrained()
        XCTAssertTrue(fault.fired)
        let operational = await runner.isQueueOperational()
        XCTAssertFalse(operational, "the drain did not finish; it could not read when its retries are due")
        XCTAssertEqual(state(of: entry), .discovered)
        fault.stop()
        // The next pass reads the queue again and answers for itself.
        _ = await runner.runUntilDrained()
        let operationalAgain = await runner.isQueueOperational()
        XCTAssertTrue(operationalAgain, "an unknown read of an earlier pass does not stop the next one")
    }

    /// The due draft re-check must not be skipped silently when its read fails.
    func testAnUnknownDraftRecheckReadEndsThePassAsUnknownAfterRecovery() async throws {
        let issue = BackupIssueRecord(
            kind: .remoteService, detail: "draft", nextAttemptAt: clock.now.addingTimeInterval(-60))
        let entry = seedEntry("draft.jpg", state: .blockedByDraft)
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .blockedByDraft, attempts: 0,
                lastError: issue.persistedValue, updatedAt: clock.now.addingTimeInterval(-60)))
        let store = try XCTUnwrap(queueStore)
        let fault = try SQLiteReadInterrupt(in: store, matching: "WHERE state = ? AND updated_at < ?")
        defer { fault.stop() }
        let runner = makeRunner()
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertTrue(fault.fired)
        XCTAssertEqual(state(of: entry), .blockedByDraft)
        let operational = await runner.isQueueOperational()
        XCTAssertFalse(operational, "the due re-check did not run, so the pass is unknown")
    }

    /// A failed read of the stored retry ordinal must not restart the backoff from its first, shortest step.
    func testAFailedRetryOrdinalReadKeepsTheStoredBackoff() async throws {
        _ = seedEntry("waiting.jpg")
        let stored = BackupIssueRecord(
            kind: .remoteService, detail: "index", nextAttemptAt: clock.now.addingTimeInterval(-1),
            automaticRetryAttempt: 3)
        XCTAssertTrue(queueStore.setRuntimeIssue(stored, for: .remoteIndexPreparation))
        let store = try XCTUnwrap(queueStore)
        // The pass reads the issue once for its status, then once more as the previous ordinal of the new failure.
        let fault = try SQLiteReadInterrupt(
            in: store, matching: "SELECT value FROM backup_sync_runtime_issue", occurrence: 2)
        defer { fault.stop() }
        _ = await makeRunner(identityResolver: PreparationFailingIdentityResolver(inner: makePipeline()))
            .runUntilDrained()
        XCTAssertTrue(fault.fired)
        XCTAssertEqual(try XCTUnwrap(queueStore.runtimeIssueForTesting(for: .remoteIndexPreparation)), stored)
    }

    /// The person's retry clears the stored backoff also when the read of that backoff fails.
    func testAFailedRetryIssueReadStillClearsTheBackoffOnManualRetry() async throws {
        XCTAssertTrue(
            queueStore.setRuntimeIssue(
                BackupIssueRecord(
                    kind: .remoteService, detail: "index", nextAttemptAt: clock.now.addingTimeInterval(64),
                    automaticRetryAttempt: 7),
                for: .remoteIndexPreparation))
        let store = try XCTUnwrap(queueStore)
        let fault = try SQLiteReadInterrupt(in: store, matching: "SELECT value FROM backup_sync_runtime_issue")
        defer { fault.stop() }
        _ = await makeRunner().makeRetryableWorkEligibleNow()
        XCTAssertTrue(fault.fired)
        XCTAssertNil(
            queueStore.runtimeIssueForTesting(for: .remoteIndexPreparation), "the retry runs without the old backoff")
    }
}

extension BackupSyncRunnerTests {
    /// The final drain of a scan stops at a due draft read that fails. It must not hand back the earlier drain's
    /// "no upload work": the controller would then skip the first index build although photos wait (#1004 B2).
    func testAnUnknownFinalDrainNeverReportsTheEarlierNoUploadWork() async throws {
        let store = try XCTUnwrap(queueStore)
        let runner = makeRunner()
        let scanDone = BackupScanSignal()
        await scanDone.markDone()
        // The first drain finds nothing to upload; the second, final drain cannot read its due drafts.
        let fault = try SQLiteReadInterrupt(in: store, matching: "WHERE state = ? AND updated_at < ?", occurrence: 2)
        defer { fault.stop() }
        let final = await PhotoLibraryBackupController.reconcileWhileScanning(
            runner: runner, scanDone: scanDone, workIntent: .automatic, queue: store)
        XCTAssertTrue(fault.fired, "the final drain's draft read must actually fail")
        XCTAssertFalse(final.leavesNoUploadWork, "an unknown final drain proves no empty queue")
        let operational = await runner.isQueueOperational()
        XCTAssertFalse(operational)
    }
}

// MARK: - #1004 B2c: recovery from transient queue failures

extension BackupSyncRunnerTests {
    /// A transient failure stops only the read that hit it. Once the database answers, the next pass backs up.
    func testATransientQueueFailureDoesNotStopTheNextPass() async throws {
        let entry = seedEntry("waiting.jpg")
        let store = try XCTUnwrap(queueStore)
        let fault = try SQLiteReadInterrupt(in: store, matching: "SELECT COUNT(*) FROM backup_sync_queue;")
        XCTAssertNil(store.count(), "the interrupted read is unknown")
        fault.stop()
        XCTAssertTrue(fault.fired)

        _ = await makeRunner().runUntilDrained()
        XCTAssertEqual(state(of: entry), .completed, "the next pass backs up once the database answers")
        XCTAssertEqual(uploader.requests.count, 1)
    }

    /// A lasting failure still stops backup: a row that does not decode is no passing failure.
    func testAnUndecodableQueueRowStillStopsTheNextPass() async throws {
        let entry = seedEntry("waiting.jpg")
        XCTAssertTrue(queueStore.synchronizeToDisk())
        let url = tempDir.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)
        try withSQLiteDatabase(at: url) {
            XCTAssertEqual(
                sqlite3_exec($0, "UPDATE backup_sync_queue SET remote_commit_reconciliation=X'7B';", nil, nil, nil),
                SQLITE_OK)
        }
        XCTAssertThrowsError(try queueStore.entry(for: entry.source, revision: entry.revision))

        _ = await makeRunner().runUntilDrained()
        XCTAssertTrue(uploader.requests.isEmpty, "a lasting failure keeps every upload stopped")
        // This assertion pins the guard: the health check keeps a lasting failure after the database answers again.
        // The empty upload list alone does not prove it, because a pass can also end without uploading for other
        // reasons.
        XCTAssertFalse(queueStore.isOperational(), "a decode failure stays recorded after the database answers")
    }

    /// A pass whose requeue of stale active rows failed must not report that no upload work is left. The rows wait
    /// for the next pass, which requeues and backs them up.
    func testAFailedStaleRequeueNeverReportsNoUploadWork() async throws {
        let entry = seedEntry("stale.jpg", state: .checking)
        let store = try XCTUnwrap(queueStore)
        let fault = try SQLiteReadInterrupt(in: store, matching: "WHEN 'checking' THEN CASE")
        let progress = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        fault.stop()
        XCTAssertTrue(fault.fired)
        XCTAssertFalse(progress.leavesNoUploadWork, "the stale row still waits for its requeue")
        XCTAssertEqual(state(of: entry), .checking, "the failed requeue changed nothing")

        _ = await makeRunner().runUntilDrained()
        XCTAssertEqual(state(of: entry), .completed, "the next pass requeues and backs up the row")
    }

    /// A failed claim ends the pass as unknown. A later health check can pass again, so a claim retried at once would
    /// run again and again for as long as the write keeps failing, for example on a full disk.
    func testAFailedClaimEndsThePassInsteadOfRetryingIt() async throws {
        let entry = seedEntry("waiting.jpg")
        let store = try XCTUnwrap(queueStore)
        let faults = try SQLiteStatementFaults(in: store, failures: 3) { $0.contains("SET state='checking'") }
        defer { faults.stop() }
        let runner = makeRunner()
        _ = await runner.runUntilDrained()
        XCTAssertEqual(faults.firedCount, 1, "a failed claim ends the pass; it is not retried at once")
        XCTAssertEqual(state(of: entry), .discovered, "the failed claim changed nothing")
        let operational = await runner.isQueueOperational()
        XCTAssertFalse(operational, "the pass that could not claim reports it unknown")

        faults.stop()
        _ = await runner.runUntilDrained()
        XCTAssertEqual(state(of: entry), .completed, "the next pass claims and backs up the row")
    }

    /// "No upload work is left" needs a pass without a recorded failure. A failure that another reader of the same
    /// connection records while the pass reads its last answer is forgotten by the health check at once, so only the
    /// pass's own failure count shows it.
    func testAFailureRecordedWhileTheLastReadRunsNeverReportsNoUploadWork() async throws {
        let control = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        XCTAssertTrue(control.leavesNoUploadWork, "fixture control: an empty queue leaves no upload work")

        let mark = try SQLiteStatementStartAction.recordedFailure(
            in: queueStore!, matching: "SELECT 1 FROM backup_sync_queue WHERE state IN")
        defer { mark.stop() }
        let progress = await makeRunner().runUntilDrained(mode: .eligibleOnly)
        XCTAssertTrue(mark.fired, "the failure was recorded while the last read ran")
        XCTAssertTrue(queueStore.isOperational(), "the health check forgot it, because the database answers")
        XCTAssertFalse(progress.leavesNoUploadWork, "a pass with a recorded failure proves no empty queue")
    }

    /// A pass that ends because its queue summary could not be read is unknown, also after the database answers
    /// again: a caller that drains again at once would read the same failure about once per second.
    func testAFailedSummaryReadEndsThePassAsUnknown() async throws {
        let entry = seedEntry("waiting.jpg")
        let fault = try SQLiteReadInterrupt(in: queueStore!, matching: "GROUP BY state, source_kind, last_error")
        let runner = makeRunner()
        _ = await runner.runUntilDrained()
        fault.stop()
        XCTAssertTrue(fault.fired)
        XCTAssertEqual(state(of: entry), .discovered, "the pass ended before it claimed anything")
        let operational = await runner.isQueueOperational()
        XCTAssertFalse(operational, "a pass that could not read its summary reports it unknown")
    }

    /// A pass whose cleared remote-index issue could not be written is unknown, also after the database answers.
    func testAFailedClearOfTheRemoteIndexIssueEndsThePassAsUnknown() async throws {
        _ = seedEntry("waiting.jpg")
        let faults = try SQLiteStatementFaults(in: queueStore!, failures: 1) {
            $0.contains("DELETE FROM backup_sync_runtime_issue")
        }
        defer { faults.stop() }
        let runner = makeRunner()
        _ = await runner.runUntilDrained()
        XCTAssertEqual(faults.firedCount, 1, "the write that clears the issue failed")
        let operational = await runner.isQueueOperational()
        XCTAssertFalse(operational, "a pass that could not clear its issue reports it unknown")
    }

    /// A pass whose remote-index issue could not be saved is unknown, also after the database answers.
    func testAFailedSaveOfTheRemoteIndexIssueEndsThePassAsUnknown() async throws {
        _ = seedEntry("waiting.jpg")
        let faults = try SQLiteStatementFaults(in: queueStore!, failures: 1) {
            $0.contains("INSERT INTO backup_sync_runtime_issue")
        }
        defer { faults.stop() }
        let runner = makeRunner(identityResolver: PreparationFailingIdentityResolver(inner: makePipeline()))
        _ = await runner.runUntilDrained()
        XCTAssertEqual(faults.firedCount, 1, "the write that saves the issue failed")
        let operational = await runner.isQueueOperational()
        XCTAssertFalse(operational, "a pass that could not save its issue reports it unknown")
    }
}

/// A background pass backs up photos on the device first (#274). Four photos in claim order A, B, C, D (oldest
/// `updatedAt` first, same revision); the local reads of A and C fail, as for originals that only iCloud holds.
extension BackupSyncRunnerTests {
    private func seedLocalReadFailureLibrary() -> [UploadBackupSyncQueueEntry] {
        let rows = [("a.heic", 40.0), ("b.heic", 30.0), ("c.heic", 20.0), ("d.heic", 10.0)].map {
            seedEntry($0.0, ageSeconds: $0.1)
        }
        resolver.setLocalReadFails(for: rows[0].source.identifier)
        resolver.setLocalReadFails(for: rows[2].source.identifier)
        return rows
    }

    private func localReadFailureHintStore() throws -> BackupLocalReadFailureHintStore {
        try XCTUnwrap(
            BackupLocalReadFailureHintStore(
                url: tempDir.appendingPathComponent(BackupLocalReadFailureHintStore.databaseFileName)))
    }

    private func hintedNames(in store: BackupLocalReadFailureHintStore) throws -> [String] {
        try XCTUnwrap(store.page(after: 0, limit: 100)).sources.map {
            URL(fileURLWithPath: $0.identifier).lastPathComponent
        }
    }

    private func uploadOrder() -> [String] {
        uploader.requests.map(\.name)
    }

    private static let inBackground: @Sendable () -> BackupThrottleInputs = {
        BackupThrottleInputs(isAppInBackground: true)
    }

    private func assertEveryPhotoBackedUpOnce(
        _ rows: [UploadBackupSyncQueueEntry], file: StaticString = #filePath, line: UInt = #line
    ) {
        for row in rows {
            XCTAssertEqual(state(of: row), .completed, row.originalFilename, file: file, line: line)
            XCTAssertEqual(
                uploader.requests.filter { $0.name == row.originalFilename }.count, 1, row.originalFilename,
                file: file, line: line)
        }
    }

    func testABackgroundPassBacksUpThePhotosOnTheDeviceFirstAndLaterSweepsTheHints() async throws {
        let rows = seedLocalReadFailureLibrary()
        let hints = try localReadFailureHintStore()
        defer { hints.close() }
        let runner = makeRunner(
            throttle: BackupThrottlePolicy(baseConcurrency: 1), throttleInputs: Self.inBackground,
            localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        let order = uploadOrder()
        XCTAssertEqual(Array(order.prefix(2)), ["b.heic", "d.heic"], "photos on the device first")
        XCTAssertEqual(Set(order.dropFirst(2)), ["a.heic", "c.heic"], "then the photos whose local read failed")
        assertEveryPhotoBackedUpOnce(rows)
        XCTAssertEqual(resolver.failedLocalReadAdmissionCount(for: rows[0].source.identifier), 2, "one wait, one read")
        XCTAssertEqual(try hintedNames(in: hints), ["a.heic", "c.heic"])

        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try hintedNames(in: hints), [], "the next pass removes the hints of backed-up photos")
    }

    func testABackgroundPassUploadsLargeVideosAndCompanions() async throws {
        let bytes: Int64 = 600_000_001
        var video = seedEntry("large.mov")
        video.byteCount = bytes
        XCTAssertTrue(queueStore.upsert(video))
        let livePhoto = seedEntry("live.heic")
        resolver.setSecondaries(["live.mov"], for: livePhoto.source.identifier)
        resolver.setSecondaryFileSize(bytes, forName: "live.mov")
        let runner = makeRunner(throttleInputs: Self.inBackground)

        let progress = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(Set(uploadOrder()), ["large.mov", "live.heic", "live.mov"])
        assertEveryPhotoBackedUpOnce([video, livePhoto])
        XCTAssertEqual(progress.waiting, 0)
    }

    @MainActor
    func testGracePassLeavesVideosOwedAndReachesPhotosBehindThem() async throws {
        let inGrace = LockedFlag(true)
        let videos = (0..<65).map { index in
            let name = "video-\(index).mov"
            return seedEntry(
                name, ageSeconds: 100,
                source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: name))
        }
        let committed = seedEntry(
            "saved.mov", source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "saved"))
        let receipt = UploadRemoteCommitReconciliation(
            source: committed.source,
            identity: UploadIdentity(
                correctedName: "saved.mov", nameHash: "nh", sha1Hex: String(repeating: "0", count: 40),
                sha1Digest: Data(repeating: 0, count: 20), contentHash: "ch"),
            receipt: UploadRemoteCommitReceipt(remoteVolumeID: "vol", remoteLinkID: "saved"))
        checker.linkVisibilityByID["saved"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        XCTAssertTrue(
            queueStore.markNeedsRemoteReconciliation(
                source: committed.source, revision: committed.revision, reconciliation: receipt, lastError: nil,
                updatedAt: committed.updatedAt))
        let laterRevision = seedEntry(
            "saved-again.mov", ageSeconds: 100, revisionOffset: 1, source: committed.source)
        let pass = UUID()
        XCTAssertTrue(queueStore.deferGraceVideo(committed.source, pass: pass))
        XCTAssertTrue(queueStore.deferGraceVideo(videos[0].source, pass: pass))
        let receipts = try queueStore.decisionEntries(
            in: .needsRemoteReconciliation, updatedBefore: .distantFuture, limit: 1,
            excludingSourcesOf: [], admittingFiles: nil, deferringGraceVideos: pass)
        XCTAssertEqual(receipts.map(\.source), [committed.source])

        let videoSources = Set((videos + [committed]).map(\.source))
        let livePhoto = seedEntry(
            "live.heic", source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "live"))
        resolver.setSecondaries(["live.mov"], for: livePhoto.source.identifier)
        let runner = makeRunner(
            throttleInputs: Self.inBackground,
            isStandaloneVideo: { videoSources.contains($0) })

        let grace = await runner.runUntilDrained(mode: .eligibleOnly, isInShortGrace: { inGrace.value })

        XCTAssertEqual(uploadOrder(), ["live.heic", "live.mov"])
        XCTAssertEqual(state(of: committed), .completed)
        XCTAssertTrue(grace.hasOutstandingWork)
        XCTAssertFalse(grace.leavesNoUploadWork)
        XCTAssertEqual(grace.waiting, 66)
        XCTAssertEqual(resolver.resolveCount(for: videos[0].source.identifier), 0)
        XCTAssertEqual(try queueStore.entry(for: videos[0].source, revision: videos[0].revision), videos[0])

        let videosOnly = await runner.runUntilDrained(mode: .eligibleOnly, isInShortGrace: { inGrace.value })

        XCTAssertEqual(uploadOrder(), ["live.heic", "live.mov"])
        XCTAssertEqual(videosOnly.waiting, 66)
        XCTAssertFalse(videosOnly.leavesNoUploadWork)
        let deferredVideos = await runner.videosDeferredInCurrentGrace()
        XCTAssertThrowsError(
            try queueStore.decisionNextRunnableDate(
                excludingSourcesOf: [], admittingFiles: nil, deferringGraceVideos: pass))
        XCTAssertNil(
            PhotoLibraryBackupController.nextDueDelay(
                in: queueStore, now: clock.now, deferringGraceVideos: deferredVideos))
        XCTAssertEqual(PhotoLibraryBackupController.nextDueDelay(in: queueStore, now: clock.now), 0)

        #if DEBUG
            let suiteName = "grace-video-request-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let controllerQueue = try XCTUnwrap(
                UploadBackupSyncQueueManifestStore(
                    url: tempDir.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
            XCTAssertTrue(controllerQueue.upsert(videos[0]))
            controllerQueue.close()
            let controller = PhotoLibraryBackupController(
                configuration: .init(accountDataDirectory: tempDir, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: uploader)
            controller.setEnabledForTesting()
            let scheduler = BackgroundWorkScheduler(runtimeState: LibraryRuntimeState())
            scheduler.accountStarted([controller.backgroundWorkUnit(owner: .iOSBackgroundTask)])
            XCTAssertTrue(scheduler.needsWindow(.photoBackup))
            await controller.shutdown()
        #endif

        for entry in videos.dropFirst() + [laterRevision] {
            XCTAssertTrue(queueStore.remove(source: entry.source, revision: entry.revision))
        }

        inGrace.value = false
        let closing = MockUploader(deliverProgress: false, beforeNetworkReservation: { inGrace.value = true })
        let late = makeRunner(
            uploader: closing, throttleInputs: Self.inBackground,
            isStandaloneVideo: { videoSources.contains($0) })
        _ = await late.runUntilDrained(mode: .eligibleOnly, isInShortGrace: { inGrace.value })

        XCTAssertTrue(closing.requests.isEmpty)
        XCTAssertEqual(try queueStore.entry(for: videos[0].source, revision: videos[0].revision), videos[0])

        inGrace.value = false
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        assertEveryPhotoBackedUpOnce([videos[0], livePhoto])
    }

    /// A hint from an earlier background pass does not move its photo in the foreground, and no new hint is written.
    func testAForegroundPassKeepsTodaysOrderAndWritesNoHint() async throws {
        let rows = seedLocalReadFailureLibrary()
        let hints = try localReadFailureHintStore()
        defer { hints.close() }
        XCTAssertTrue(hints.insert(rows[0].source))
        let runner = makeRunner(throttle: BackupThrottlePolicy(baseConcurrency: 1), localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(uploadOrder(), ["a.heic", "b.heic", "c.heic", "d.heic"])
        assertEveryPhotoBackedUpOnce(rows)
        XCTAssertEqual(try hintedNames(in: hints), ["a.heic"], "the old hint stays until a sweep, no new one")
    }

    /// "Back up now" keeps today's order, also when the device locks during the pass.
    func testAPassThePersonStartedKeepsTodaysOrderInTheBackground() async throws {
        let rows = seedLocalReadFailureLibrary()
        let hints = try localReadFailureHintStore()
        defer { hints.close() }
        let runner = makeRunner(
            throttle: BackupThrottlePolicy(baseConcurrency: 1), throttleInputs: Self.inBackground,
            localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly, workIntent: .userInitiated)

        XCTAssertEqual(uploadOrder(), ["a.heic", "b.heic", "c.heic", "d.heic"])
        assertEveryPhotoBackedUpOnce(rows)
        XCTAssertEqual(try hintedNames(in: hints), [])
    }

    func testWithoutAHintStoreABackgroundPassKeepsTodaysOrder() async throws {
        let rows = seedLocalReadFailureLibrary()
        let runner = makeRunner(throttle: BackupThrottlePolicy(baseConcurrency: 1), throttleInputs: Self.inBackground)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(uploadOrder(), ["a.heic", "b.heic", "c.heic", "d.heic"])
        assertEveryPhotoBackedUpOnce(rows)
    }

    /// A hint that cannot be stored never lets a photo wait: its next claim could not order it last. Another
    /// connection holds the write lock of the hint file, so the list loads but no hint can be written.
    func testAHintThatCannotBeStoredNeverLetsAPhotoWait() async throws {
        let rows = seedLocalReadFailureLibrary()
        let url = tempDir.appendingPathComponent(BackupLocalReadFailureHintStore.databaseFileName)
        let hints = try XCTUnwrap(
            BackupLocalReadFailureHintStore(
                url: url, policy: LibraryDatabasePolicy(mmapBytes: 0, cacheSizeKiB: 2_048, busyTimeoutMs: 0)))
        defer { hints.close() }
        var blocker: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &blocker), SQLITE_OK)
        defer { sqlite3_close(blocker) }
        XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
        defer { sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil) }
        XCTAssertNotNil(hints.page(after: 0, limit: 1), "the list still loads")
        XCTAssertFalse(hints.insert(rows[1].source), "no hint can be written")
        let runner = makeRunner(
            throttle: BackupThrottlePolicy(baseConcurrency: 1), throttleInputs: Self.inBackground,
            localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(uploadOrder(), ["a.heic", "b.heic", "c.heic", "d.heic"])
        assertEveryPhotoBackedUpOnce(rows)
        XCTAssertEqual(resolver.failedLocalReadAdmissionCount(for: rows[0].source.identifier), 1)
    }

    /// A queue that cannot say whether a photo is hinted answers `unknown`, and an unknown photo never waits.
    func testAnUnknownAnswerNeverLetsAPhotoWait() async throws {
        let rows = seedLocalReadFailureLibrary()
        let hints = try localReadFailureHintStore()
        defer { hints.close() }
        let queue = SpyQueueStore(inner: try XCTUnwrap(queueStore), log: BackupEventLog())
        // Every write would succeed, so only the unknown answer keeps the photos from waiting.
        queue.acceptsLocalReadFailureHints = true
        let runner = makeRunner(
            queue: queue, throttle: BackupThrottlePolicy(baseConcurrency: 1), throttleInputs: Self.inBackground,
            localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(uploadOrder(), ["a.heic", "b.heic", "c.heic", "d.heic"])
        assertEveryPhotoBackedUpOnce(rows)
        XCTAssertEqual(try hintedNames(in: hints), [])
    }

    /// Two revisions of one photo in one claim: the first waits, the second reads at once instead of waiting again.
    /// Two upload slots let one claim return both revisions. The admission bound of the test resolver fails the item if
    /// a source waits more than once.
    func testASourceWaitsAtMostOncePerPass() async throws {
        let older = seedEntry("e.heic", ageSeconds: 50, revisionOffset: -1)
        let newer = seedEntry("e.heic", ageSeconds: 50)
        resolver.setLocalReadFails(for: newer.source.identifier)
        let hints = try localReadFailureHintStore()
        defer { hints.close() }
        let runner = makeRunner(
            throttle: BackupThrottlePolicy(baseConcurrency: 2), throttleInputs: Self.inBackground,
            localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        // The first revision waits; the second reads at once and backs up the current file, so the first then finds
        // the photo backed up. A second wait would add one more read.
        XCTAssertEqual(resolver.failedLocalReadAdmissionCount(for: newer.source.identifier), 2, "one wait, one read")
        XCTAssertNotEqual(state(of: newer), .failed)
        XCTAssertNotEqual(state(of: older), .failed)
        XCTAssertEqual(uploader.requests.filter { $0.name == "e.heic" }.count, 1)
    }

    /// The check of a photo that the person dismissed after Photos reported it missing never waits: it keeps today's
    /// check, and no hint is written for it.
    func testTheCheckOfADismissedPhotoNeverWaits() async throws {
        let entry = seedLibraryEntry("IMG_RECHECK.HEIC")
        let reason = BackupIssueRecord(kind: .sourceMissing, detail: "backup.issue_source_missing").persistedValue
        XCTAssertTrue(
            queueStore.updateState(
                source: entry.source, revision: entry.revision, state: .discovered, attempts: 0, lastError: reason,
                updatedAt: clock.now.addingTimeInterval(-60)))
        XCTAssertEqual(
            try queueStore.entry(for: entry.source, revision: entry.revision)?.isDismissedSourceRecheck, true)
        resolver.setLocalReadFails(for: entry.source.identifier)
        let hints = try localReadFailureHintStore()
        defer { hints.close() }
        let runner = makeRunner(throttleInputs: Self.inBackground, localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(resolver.failedLocalReadAdmissionCount(for: entry.source.identifier), 1, "read once, no wait")
        XCTAssertEqual(try hintedNames(in: hints), [])
    }

    /// A photo hinted in an earlier pass comes last and then downloads at once, without waiting again.
    func testAPhotoHintedBeforeTheClaimDownloadsWithoutWaiting() async throws {
        let rows = seedLocalReadFailureLibrary()
        let hints = try localReadFailureHintStore()
        defer { hints.close() }
        XCTAssertTrue(hints.insert(rows[0].source))
        let runner = makeRunner(
            throttle: BackupThrottlePolicy(baseConcurrency: 1), throttleInputs: Self.inBackground,
            localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(Array(uploadOrder().prefix(2)), ["b.heic", "d.heic"])
        assertEveryPhotoBackedUpOnce(rows)
        XCTAssertEqual(resolver.failedLocalReadAdmissionCount(for: rows[0].source.identifier), 1, "no second wait")
        XCTAssertEqual(resolver.failedLocalReadAdmissionCount(for: rows[2].source.identifier), 2)
    }

    /// A Live Photo whose photo reads locally but whose video does not waits as a whole, then backs up both.
    func testALivePhotoWhoseVideoReadFailsWaitsAsAWhole() async throws {
        let rows = seedLocalReadFailureLibrary()
        resolver.setSecondaries(["a.mov"], for: rows[0].source.identifier)
        let hints = try localReadFailureHintStore()
        defer { hints.close() }
        let runner = makeRunner(
            throttle: BackupThrottlePolicy(baseConcurrency: 1), throttleInputs: Self.inBackground,
            localReadFailureHints: hints)

        _ = await runner.runUntilDrained(mode: .eligibleOnly)

        XCTAssertEqual(Array(uploadOrder().prefix(2)), ["b.heic", "d.heic"])
        XCTAssertEqual(uploader.requests.filter { $0.name == "a.mov" }.count, 1)
        assertEveryPhotoBackedUpOnce(rows)
    }
}
