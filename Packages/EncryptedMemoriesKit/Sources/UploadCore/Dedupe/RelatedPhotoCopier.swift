import Foundation
import PhotosCore

extension UploadDuplicateChecking {
    func isStandaloneMain(_ linkID: String) async throws -> Bool {
        try await linkVisibility(of: [linkID])[linkID]?.rootCopyAnswer == .activeMain
    }
}

/// One error from the shared copy helper that each caller maps to its own domain error.
public enum RelatedPhotoCopyError: Error, Equatable {
    /// Another client's draft occupies the upload name. The operation stays resumable. `occupiedName` is the
    /// upload name that the draft blocks; `sourceFilename` is the file the copy was made from, for messages
    /// that name the person's file.
    case blockedByForeignDraft(occupiedName: String, sourceFilename: String)
}

/// Downloads a source file and makes it a standalone photo under the copy rule that ignores the source compound.
///
/// The upload dedupe rule could link the copy to its own source. `RelatedPhotoCopyPolicy.decide` decides adoption or upload instead. Every identity
/// read and the upload happen here for both burst favorites and Revert to Original.
public struct RelatedPhotoCopier: Sendable {
    private let uploader: any PhotoUploading
    private let duplicateChecker: any UploadDuplicateChecking
    private let provider: any OriginalFileProvider
    private let tempDirectory: URL
    private let currentClientUID: String?

    public init(
        uploader: any PhotoUploading,
        duplicateChecker: any UploadDuplicateChecking,
        provider: any OriginalFileProvider,
        tempDirectory: URL,
        currentClientUID: String?
    ) {
        self.uploader = uploader
        self.duplicateChecker = duplicateChecker
        self.provider = provider
        self.tempDirectory = tempDirectory
        self.currentClientUID = currentClientUID
    }

    /// Downloads `sourceUID` into a fresh work directory, computes its content identity, decides adoption or upload
    /// via `RelatedPhotoCopyPolicy.decide`, and uploads under `uploadName` with `extraMetadata` appended to the
    /// source's additional metadata. The download takes the first half of the reported progress and the upload the
    /// second half. A retry repeats no write twice.
    public func makeStandaloneCopy(
        sourceUID: PhotoUID,
        source: SeriesMemberSource,
        uploadName: String,
        extraMetadata: [PhotoUploadAdditionalMetadata],
        sourceLinkID: String,
        compoundLinkIDs: Set<String>,
        canAdopt: (@Sendable (PhotoUID) async throws -> Bool)? = nil,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> PhotoUID {
        let workDirectory = tempDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDirectory) }

        let fileURL = workDirectory.appendingPathComponent(uploadName)
        try await provider.writeOriginal(for: sourceUID, to: fileURL, onProgress: { onProgress($0 * 0.5) })

        let sha1Digest = try UploadContentSHA1.digest(ofFileAt: fileURL)
        let nameHash = try await duplicateChecker.nameHash(forCorrectedName: uploadName)
        let contentHash = try await duplicateChecker.contentHash(
            forSHA1Hex: UploadContentSHA1.hexString(digest: sha1Digest))
        let items = try await duplicateChecker.findDuplicates(nameHashes: [nameHash])
        var excluded = compoundLinkIDs
        var seen = Set<String>()
        let matches = items.compactMap { item -> String? in
            guard let id = RelatedPhotoCopyPolicy.match(item, nameHash: nameHash, contentHash: contentHash),
                id != sourceLinkID, !compoundLinkIDs.contains(id), seen.insert(id).inserted
            else { return nil }
            return id
        }
        // A burst can match other frames and other bursts before an independent photo. Read their roles once.
        let roles =
            canAdopt == nil && !matches.isEmpty
            ? try await duplicateChecker.linkVisibility(batching: matches, requiresCompleteResponse: true) : [:]
        let mains = matches.filter { roles[$0]?.rootCopyAnswer == .activeMain }
        let tags = mains.isEmpty ? [:] : try await duplicateChecker.reviewTags(ofMainLinks: mains)
        for link in matches {
            try Task.checkCancellation()
            if let canAdopt {
                guard try await duplicateChecker.isStandaloneMain(link) else {
                    throw UploadError.internalFailure(.copyRoleUnavailable)
                }
                if try await canAdopt(PhotoUID(volumeID: sourceUID.volumeID, nodeID: link)) { break }
            } else if roles[link]?.rootCopyAnswer == .activeMain, let categories = tags?[link] {
                if !categories.contains(PhotoTag.bursts.rawValue) { break }
            } else {
                guard let role = roles[link], role.rootCopyAnswer == .elsewhere,
                    let parent = role.mainPhotoLinkID, !parent.isEmpty, parent != link
                else { throw UploadError.internalFailure(.copyRoleUnavailable) }
            }
            excluded.insert(link)
        }
        let decision = RelatedPhotoCopyPolicy.decide(
            nameHash: nameHash, contentHash: contentHash, remoteItems: items, sourceLinkID: sourceLinkID,
            compoundLinkIDs: excluded, currentClientUID: currentClientUID)
        switch decision {
        case .adopt(let remoteLinkID):
            return PhotoUID(volumeID: sourceUID.volumeID, nodeID: remoteLinkID)
        case .blockedByForeignDraft:
            throw RelatedPhotoCopyError.blockedByForeignDraft(
                occupiedName: uploadName, sourceFilename: source.filename)
        case .upload(let replacingDraft):
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let token = UUID()
            var request = PhotoUploadRequest(
                queueItemID: UUID(),
                cancellationToken: token,
                fileURL: fileURL,
                name: uploadName,
                mediaType: source.mediaType,
                fileSize: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                captureTime: source.captureTime,
                modificationDate: source.modificationDate,
                // No bursts tag and no main photo: the copy is a plain standalone photo.
                tags: [],
                additionalMetadata: source.additionalMetadata + extraMetadata,
                expectedSHA1: sha1Digest,
                overrideExistingDraft: replacingDraft
            )
            let uploader = self.uploader
            let reservation = try await uploader.reserveNetwork(allowsExpensiveNetwork: request.allowsExpensiveNetwork)
            defer { reservation.release() }
            request.networkReservation = reservation
            let reservedRequest = request
            let cancellation = BackupUploadCancellation()
            let uid: PhotoUID
            do {
                uid = try await withTaskCancellationHandler {
                    try await uploader.upload(reservedRequest) { progress in
                        if progress.phase == .uploading { onProgress(0.5 + progress.fraction * 0.5) }
                    }
                } onCancel: {
                    // Task cancellation does not reach the native upload; only its token stops it.
                    Task { await cancellation.request(uploader: uploader, token: token) }
                }
            } catch {
                // Join the native cancellation, so the upload has stopped before the operation reports it.
                if Task.isCancelled { await cancellation.request(uploader: uploader, token: token) }
                throw error
            }
            await duplicateChecker.recordUploaded(contentHash: contentHash, remoteLinkID: uid.nodeID)
            return uid
        }
    }
}
