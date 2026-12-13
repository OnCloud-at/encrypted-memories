import Foundation
import PhotosCore
import ProtonDriveSDK

/// The SDK calls that read thumbnails, so the reader runs without a signed-in Proton client.
protocol SDKThumbnailClient: Sendable {
    func enumerateNodes(
        nodeUids: [SDKNodeUid],
        cancellationToken: UUID,
        onNodeEnumerated: @escaping NodeCallback
    ) async throws
    func cancelEnumerateNodes(cancellationToken: UUID) async throws
    func downloadThumbnails(
        revisionUids: [SDKRevisionUid],
        type: ThumbnailData.ThumbnailType,
        cancellationToken: UUID,
        onThumbnailDownloaded: @escaping ThumbnailCallback
    ) async throws
    func cancelPhotoThumbnailsDownload(cancellationToken: UUID) async throws
}

extension EncryptedMemoriesClient: SDKThumbnailClient {}

/// What the SDK answered for one photo.
enum SDKThumbnailAnswer: Equatable, Sendable {
    case data(Data)
    /// The SDK has no thumbnail for the photo, or could not decrypt it. The reason is short and holds no private data.
    case unavailable(String)
}

/// Reads thumbnails and previews by the active revision of each photo.
///
/// The SDK downloads a thumbnail by revision. The reader asks for the active revision of every photo with one node
/// read for the batch, and then starts one download for the revisions that it found. A photo that the node read did not
/// deliver is deleted or unknown: the reader starts no download for it and gives no answer, so the caller keeps it
/// unknown. An answer for a revision that the reader did not ask for is dropped. A failure that the SDK reports
/// for the whole stream ends the read with that error, after the answers that arrived before it.
enum SDKThumbnailReader {
    static func read(
        _ uids: [PhotoUID],
        type: ThumbnailData.ThumbnailType,
        client: any SDKThumbnailClient,
        onAnswer: @escaping @Sendable (PhotoUID, SDKThumbnailAnswer) -> Void
    ) async throws {
        let revisions = try await activeRevisions(of: uids, client: client)
        guard !revisions.isEmpty else { return }
        let photoByRevision = Dictionary(
            revisions.map { ($0.value.sdkCompatibleIdentifier, $0.key) }, uniquingKeysWith: { first, _ in first })
        let streamFailure = SDKEnumerationCollector<Void>()
        try await SDKCancellableOperation.run { token in
            try await client.downloadThumbnails(
                revisionUids: uids.compactMap { revisions[$0] },
                type: type,
                cancellationToken: token,
                onThumbnailDownloaded: { result in
                    switch result {
                    case .success(let item?):
                        guard let uid = photoByRevision[item.revisionUid.sdkCompatibleIdentifier] else { return }
                        switch item.result {
                        case .success(let data): onAnswer(uid, .data(data))
                        case .failure(let error): onAnswer(uid, .unavailable(error.localizedDescription))
                        }
                    case .success(nil):
                        break
                    case .failure(let error):
                        streamFailure.receive(.failure(error))
                    }
                }
            )
        } cancel: { token in
            try? await client.cancelPhotoThumbnailsDownload(cancellationToken: token)
        }
        _ = try streamFailure.collected()
    }

    private static func activeRevisions(
        of uids: [PhotoUID], client: any SDKThumbnailClient
    ) async throws -> [PhotoUID: SDKRevisionUid] {
        let collector = SDKEnumerationCollector<DriveNode>()
        try await SDKCancellableOperation.run { token in
            try await client.enumerateNodes(
                nodeUids: uids.map { SDKNodeUid(volumeID: $0.volumeID, nodeID: $0.nodeID) },
                cancellationToken: token,
                onNodeEnumerated: { collector.receive($0) })
        } cancel: { token in
            try? await client.cancelEnumerateNodes(cancellationToken: token)
        }
        var revisions: [PhotoUID: SDKRevisionUid] = [:]
        for node in try collector.collected() {
            let found: (uid: SDKNodeUid, revision: SDKRevisionUid)
            switch node {
            case .photo(let node): found = (node.uid, node.activeRevision.uid)
            case .file(let node): found = (node.uid, node.activeRevision.uid)
            case .folder, .album: continue
            }
            revisions[PhotoUID(volumeID: found.uid.volumeID, nodeID: found.uid.nodeID)] = found.revision
        }
        return revisions
    }
}
