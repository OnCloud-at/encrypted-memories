import Foundation

/// Ephemeral, bounded liveness for work performed before the SDK upload starts. Values are fractions rather
/// than byte counters because PhotoKit exposes truthful iCloud progress even when the final resource size is
/// not known yet. Callers quantize updates; no progress value is persisted.
public struct BackupResourcePreparationProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable { case identity, materializing }
    public let phase: Phase
    public let fraction: Double
    public let resourceIndex: Int
    public let resourceCount: Int

    public init(phase: Phase, fraction: Double, resourceIndex: Int = 0, resourceCount: Int = 1) {
        self.phase = phase
        self.fraction = min(1, max(0, fraction))
        self.resourceCount = max(1, resourceCount)
        self.resourceIndex = min(max(0, resourceIndex), self.resourceCount - 1)
    }

    /// Reserve the final 30% of an item for upload/finalization. A duplicate can jump from identity to
    /// terminal; a real upload continues monotonically once byte transfer catches this preparation floor.
    public var completedItemEquivalent: Double {
        switch phase {
        case .identity: return fraction * 0.45
        case .materializing:
            let aggregate = (Double(resourceIndex) + fraction) / Double(resourceCount)
            return 0.45 + aggregate * 0.25
        }
    }
}

public typealias BackupResourcePreparationHandler = @Sendable (BackupResourcePreparationProgress) -> Void

/// Value wrapper used by deferred async materializers. Closure parameters are non-escaping by default;
/// wrapping the callback lets PhotoKit retain it for the lifetime of an asynchronous resource request.
public struct BackupResourcePreparationReporter: Sendable {
    private let handler: BackupResourcePreparationHandler

    public init(_ handler: @escaping BackupResourcePreparationHandler) {
        self.handler = handler
    }

    public func callAsFunction(_ progress: BackupResourcePreparationProgress) {
        handler(progress)
    }
}

/// A resource whose upload descriptor can be materialized late. Primary and secondary resources share
/// one implementation: a progress materializer wins, a plain one runs without progress, and without
/// either the descriptor is already readable.
public protocol BackupResourceMaterializing: Sendable {
    var descriptor: UploadResourceDescriptor { get }
    var materializeWithProgress:
        (@Sendable (BackupResourcePreparationReporter) async throws -> UploadResourceDescriptor)?
    { get }
}

public extension BackupResourceMaterializing {
    func materializedDescriptor() async throws -> UploadResourceDescriptor {
        try await materializedDescriptor(onPreparationProgress: { _ in })
    }

    func materializedDescriptor(
        onPreparationProgress: @escaping BackupResourcePreparationHandler
    ) async throws -> UploadResourceDescriptor {
        if let materializeWithProgress {
            return try await materializeWithProgress(BackupResourcePreparationReporter(onPreparationProgress))
        }
        return descriptor
    }

    var hasDeferredMaterialization: Bool {
        materializeWithProgress != nil
    }
}

extension BackupResourceMaterializing {
    static func materializer(
        _ materialize: (@Sendable () async throws -> UploadResourceDescriptor)?,
        withProgress materializeWithProgress: (
            @Sendable (BackupResourcePreparationReporter) async throws -> UploadResourceDescriptor
        )?
    ) -> (@Sendable (BackupResourcePreparationReporter) async throws -> UploadResourceDescriptor)? {
        if let materializeWithProgress {
            return materializeWithProgress
        }
        if let materialize {
            return { _ in try await materialize() }
        }
        return nil
    }
}

/// One secondary resource of a compound (a Live Photo's paired video): uploaded after the
/// primary with `mainPhotoUID` pointing at it, deduped through the same pipeline.
public struct BackupSecondaryResource: BackupResourceMaterializing {
    /// `descriptor.source.resource` must be a secondary role (e.g. `.livePairedVideo`).
    public let descriptor: UploadResourceDescriptor
    public let mediaType: String
    public let additionalMetadata: [PhotoUploadAdditionalMetadata]
    /// Optional deferred materialization. PhotoKit can hash originals in place for dedupe and only
    /// export bytes when Core has proven an upload is necessary. File-backed sources leave this nil.
    public let materializeWithProgress:
        (@Sendable (BackupResourcePreparationReporter) async throws -> UploadResourceDescriptor)?

    public init(
        descriptor: UploadResourceDescriptor,
        mediaType: String,
        additionalMetadata: [PhotoUploadAdditionalMetadata] = [],
        materialize: (@Sendable () async throws -> UploadResourceDescriptor)? = nil,
        materializeWithProgress: (
            @Sendable (BackupResourcePreparationReporter) async throws -> UploadResourceDescriptor
        )? = nil
    ) {
        self.descriptor = descriptor
        self.mediaType = mediaType
        self.additionalMetadata = additionalMetadata
        self.materializeWithProgress = Self.materializer(materialize, withProgress: materializeWithProgress)
    }
}

extension BackupResolvedResource {
    /// The descriptor of the primary or secondary resource of this source, or nil when the photo has none.
    func descriptor(of source: UploadSourceIdentity) -> UploadResourceDescriptor? {
        if descriptor.source == source { return descriptor }
        return secondaries.first { $0.descriptor.source == source }?.descriptor
    }
}

/// A queue entry rematerialized into everything the pipeline and uploader need. The queue stores
/// only identities and revisions; adapters rebuild the concrete resource when work actually runs
/// (after a relaunch the original export/URL may be gone, so this is the resume seam).
public struct BackupResolvedResource: BackupResourceMaterializing {
    /// Snapshot of the source revision recorded after a successful backup.
    /// It can be newer than the queued revision when the source changed after scanning.
    public let candidate: UploadBackupAssetCandidate
    /// Pipeline and upload input for the compound's primary resource.
    public let descriptor: UploadResourceDescriptor
    public let mediaType: String
    public let additionalMetadata: [PhotoUploadAdditionalMetadata]
    /// Best local capture-time evidence (file creation date for folder sync, PHAsset creation
    /// date for photo-library assets) - drives the remote timeline placement.
    public let captureDate: Date
    public let photoLibraryEditTime: Date?
    /// Secondary resources of the compound, uploaded after the primary settles. Empty for plain
    /// files and non-Live photo-library assets.
    public let secondaries: [BackupSecondaryResource]
    /// Optional deferred materialization for the primary resource. The descriptor already carries
    /// its streamed digest and byte count, so dedupe never needs a temp file for known duplicates.
    public let materializeWithProgress:
        (@Sendable (BackupResourcePreparationReporter) async throws -> UploadResourceDescriptor)?
    /// Releases any temporary exports this resource materialized (e.g. PhotoKit originals streamed
    /// into the temp store). The runner calls it once the entry settles - success, park, or revert -
    /// so exports are freed per item instead of piling up until the whole pass ends. `nil` when the
    /// resource points at a durable location the pipeline must not delete (e.g. a user's real file).
    public let cleanup: (@Sendable () -> Void)?
    /// The compound leaves out the Live Photo video that Photos still reports missing after the runner's checks, so
    /// the photo backs up without the Live Photo tag. Held in memory for this pass only; the queue never stores it.
    public let omitsMissingPairedVideo: Bool
    /// The compound leaves out the edit recipe (adjustmentData) that Photos reports missing, as
    /// `BackupEditRecipeOmission` allows, so the edited photo backs up from its original and render. Held in memory
    /// for this pass only; the queue never stores it.
    public let omitsMissingEditRecipe: Bool

    public init(
        candidate: UploadBackupAssetCandidate,
        descriptor: UploadResourceDescriptor,
        mediaType: String,
        additionalMetadata: [PhotoUploadAdditionalMetadata] = [],
        captureDate: Date,
        secondaries: [BackupSecondaryResource] = [],
        photoLibraryEditTime: Date? = nil,
        photoLibraryCreationDate: Date? = nil,
        externalIdentifierIsUnique: Bool = false,
        materialize: (@Sendable () async throws -> UploadResourceDescriptor)? = nil,
        materializeWithProgress: (
            @Sendable (BackupResourcePreparationReporter) async throws -> UploadResourceDescriptor
        )? = nil,
        cleanup: (@Sendable () -> Void)? = nil,
        omitsMissingPairedVideo: Bool = false,
        omitsMissingEditRecipe: Bool = false
    ) {
        self.omitsMissingPairedVideo = omitsMissingPairedVideo
        self.omitsMissingEditRecipe = omitsMissingEditRecipe
        self.candidate = candidate
        let photos = additionalMetadata.first { $0.name == "iOS.photos" }.flatMap {
            try? JSONDecoder().decode(PhotoUploadMetadataEncoder.IOSPhotos.self, from: $0.utf8JsonValue)
        }
        self.photoLibraryEditTime = photoLibraryEditTime
        let originalRoles = ["photoKit.originalPhoto.", "photoKit.originalVideo."]
        let originals = Set(
            secondaries.compactMap { secondary -> String? in
                guard originalRoles.contains(where: secondary.descriptor.source.resource.rawValue.hasPrefix),
                    let digest = secondary.descriptor.precomputedSHA1Digest
                else { return nil }
                return UploadContentSHA1.hexString(digest: digest)
            })
        self.descriptor = descriptor.withPhotoLibraryIdentity(
            identifier: photos?.iCloudID ?? candidate.snapshot.externalIdentity?.identifier,
            edited: candidate.snapshot.editRevision == .unavailable, editTime: photoLibraryEditTime,
            creationDate: photoLibraryCreationDate, isUnique: externalIdentifierIsUnique,
            originalSHA1Hex: originals,
            seriesMemberSHA1Hex: Set(
                secondaries.compactMap { secondary in
                    guard secondary.descriptor.source.resource.isBurstMember else { return nil }
                    return secondary.descriptor.precomputedSHA1Digest.map(UploadContentSHA1.hexString(digest:))
                }))
        self.mediaType = mediaType
        self.additionalMetadata = additionalMetadata
        self.captureDate = captureDate
        self.secondaries = secondaries
        self.materializeWithProgress = Self.materializer(materialize, withProgress: materializeWithProgress)
        self.cleanup = cleanup
    }
}

/// The source read that asks for admission.
public enum BackupResourceRead: Sendable, Equatable {
    /// A read that may use the network: the start of a resolve, or the copy of a file that Core chose to upload.
    case sourceRead
    /// The identity pass reads the original once more with network access because its local read failed: the original
    /// is only in iCloud, the library volume is offline, or the local read failed for another reason.
    case afterFailedLocalRead
}

/// Rechecks the runner's admission immediately before a source read starts network access.
public typealias BackupResourceReadAdmission = @Sendable (BackupResourceRead) throws -> Void

/// Platform seam: turn a persisted queue entry back into a readable local resource.
/// When a resolver may leave out the edit recipe (adjustmentData) of an edit that Photos reports missing, so the
/// photo backs up from its original and render. The recipe is a file of its own; for some edited photos Photos lists
/// it without that file. A read on the device that reports it missing proves that; a download from iCloud that stops
/// part-way can report a missing resource too, so a recipe that only the networked read misses keeps its checks.
public enum BackupEditRecipeOmission: Sendable, Equatable {
    /// The recipe keeps its failure: an album backup, or a photo the person dismissed.
    case never
    /// Before the last check: only a recipe that the read on the device already reports missing (#1615).
    case whenMissingOnDevice
    /// The last check of a row whose file Photos reports missing: a recipe that Photos still reports missing (#1607).
    case whenReportedMissing
}

/// Contract: return `nil` when the source is verifiably gone, which removes its queue work.
/// Throw for transient problems so the runner applies its retry policy.
public protocol BackupResourceResolving: Sendable {
    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource?
    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler
    ) async throws -> BackupResolvedResource?
    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission
    ) async throws -> BackupResolvedResource?
    /// `omittingMissingPairedVideo` is true on the last check of a row whose file Photos reports missing. A resolver
    /// may then leave out a Live Photo video that Photos still reports missing and set `omitsMissingPairedVideo`.
    /// `omittingMissingEditRecipe` says when a resolver may leave out an edit recipe that Photos reports missing and
    /// set `omitsMissingEditRecipe`. Every other failure throws as usual.
    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission,
        omittingMissingPairedVideo: Bool,
        omittingMissingEditRecipe: BackupEditRecipeOmission
    ) async throws -> BackupResolvedResource?
    /// The folder files that a backup pass may claim now. Nil admits every row; only a resolver that refuses files of an
    /// unreachable folder returns a filter, so that the pass never claims them (#1583).
    func fileClaimFilter() -> BackupFileClaimFilter?
}

public extension BackupResourceResolving {
    func fileClaimFilter() -> BackupFileClaimFilter? { nil }

    /// A resolver without Live Photo videos resolves the whole entry and never leaves anything out.
    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission,
        omittingMissingPairedVideo: Bool,
        omittingMissingEditRecipe: BackupEditRecipeOmission
    ) async throws -> BackupResolvedResource? {
        try await resolve(entry, onPreparationProgress: onPreparationProgress, readAdmission: readAdmission)
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission
    ) async throws -> BackupResolvedResource? {
        try readAdmission(.sourceRead)
        return try await resolve(entry, onPreparationProgress: onPreparationProgress)
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler
    ) async throws -> BackupResolvedResource? {
        try await resolve(entry)
    }
}

/// A file whose watched folder the app cannot reach now, for example on a drive that is not mounted. A missing file
/// there proves nothing, so the backup keeps its row and tries it again in a later pass (#1583).
public struct BackupSourceLocationUnavailableError: Error, Sendable, Equatable {
    public init() {}
}

/// The file-URL resolver shared by every platform's folder/file backup path. Reads current
/// attributes so a file edited after the scan is backed up as it exists now. Security-scoped
/// access (macOS sandbox bookmarks) is session-scoped by the platform layer around the whole
/// sync pass - this resolver only touches the file system.
public struct FileBackupResourceResolver: BackupResourceResolving {
    /// The watched folders now. Without it every missing file counts as deleted.
    private let scope: (@Sendable () -> WatchedFolderScope)?
    /// The volume that holds a path now, nil when it cannot be read (`WatchedFolderScope.claimFilter`, #1628).
    private let volumeAt: @Sendable (String) -> String?

    public init(
        scope: (@Sendable () -> WatchedFolderScope)? = nil,
        volumeAt: @escaping @Sendable (String) -> String? = { _ in nil }
    ) {
        self.scope = scope
        self.volumeAt = volumeAt
    }

    public func fileClaimFilter() -> BackupFileClaimFilter? {
        scope?().claimFilter(volumeAt: volumeAt)
    }

    public func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        guard entry.source.kind == .fileURL else {
            throw UploadError.internalFailure(.backupResolverUnsupportedSource(kind: entry.source.kind))
        }
        let url = URL(fileURLWithPath: entry.source.identifier)
        // A file that may lie in a folder the app cannot reach now is not read at all (#1227). The rule is the one of
        // the claim, so a claim and this read never disagree.
        if fileClaimFilter()?.admits(path: url.path) == false { throw BackupSourceLocationUnavailableError() }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as NSError
            where (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
        {
            // A missing file proves a deletion only while its folder is still there: the drive can go away during the
            // read.
            if fileClaimFilter()?.admits(path: url.path) == false { throw BackupSourceLocationUnavailableError() }
            return nil
        }

        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date) ?? Date()
        let fileFallback = UploadCaptureDateReader.fileSystemFallback(from: attributes, default: modified)
        let captureDate = await UploadCaptureDateReader.captureDate(for: url, fallback: fileFallback)
        let filename = url.lastPathComponent

        let snapshot = UploadBackupAssetSnapshot(
            source: entry.source,
            revision: UploadBackupRevision(date: modified),
            editRevision: .unavailable,
            resourceCount: 1
        )
        let descriptor = UploadResourceDescriptor(
            source: entry.source,
            fileURL: url,
            filename: filename,
            fileSize: fileSize,
            modificationDate: modified
        )
        return BackupResolvedResource(
            candidate: UploadBackupAssetCandidate(snapshot: snapshot, originalFilename: filename, byteCount: fileSize),
            descriptor: descriptor,
            mediaType: SupportedMedia.mimeType(for: url) ?? "application/octet-stream",
            captureDate: captureDate
        )
    }
}
