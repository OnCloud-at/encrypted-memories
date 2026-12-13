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
    /// The photo has no thumbnail for good: the SDK has none, cannot decrypt it, or cannot read the photo. The caller
    /// stops asking for it. The reason is short, and it can name a node.
    case unavailable(String)
}

/// Reads thumbnails and previews by the active revision of each photo.
///
/// The SDK downloads a thumbnail by revision. The reader asks for the active revision of every photo with one node
/// read for the batch, and then starts one download for the revisions that it found:
/// - A photo that the node read does not deliver is gone. It gets the answer "not found" and no download.
/// - The native node read ends at the first photo whose own read fails (for example a missing key). The reader then
///   reads the photos one by one, so that photo gets its own refusal and its neighbours keep their thumbnails. When
///   every one of these reads fails, nothing points at one photo, and the read fails with the error of the batch.
///   Cancellation ends the read at once.
/// - A node or an answer for a revision that the reader did not ask for is dropped.
/// - A failure that the SDK reports for the whole download stream ends the read with that error, after the answers
///   that arrived before it.
enum SDKThumbnailReader {
    /// The most node reads that run at once when the reader reads the photos of a failed batch one by one.
    private static let isolatedReadLimit = 4

    static func read(
        _ uids: [PhotoUID],
        type: ThumbnailData.ThumbnailType,
        client: any SDKThumbnailClient,
        onAnswer: @escaping @Sendable (PhotoUID, SDKThumbnailAnswer) -> Void
    ) async throws {
        let requested = uids.reduce(into: [PhotoUID]()) { if !$0.contains($1) { $0.append($1) } }
        let nodes = try await activeRevisions(of: requested, client: client)
        for uid in requested {
            if let reason = nodes.failures[uid] {
                onAnswer(uid, .unavailable(reason))
            } else if nodes.revisions[uid] == nil {
                onAnswer(uid, .unavailable("not found"))
            }
        }
        let revisionUids = requested.compactMap { nodes.revisions[$0] }
        guard !revisionUids.isEmpty else { return }
        let photoByRevision = Dictionary(
            nodes.revisions.map { ($0.value.sdkCompatibleIdentifier, $0.key) }, uniquingKeysWith: { first, _ in first })
        let streamFailure = SDKEnumerationCollector<Void>()
        try await SDKCancellableOperation.run { token in
            try await client.downloadThumbnails(
                revisionUids: revisionUids,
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

    /// The active revision of each requested photo that the node read delivered, and the reason for each photo whose
    /// own node read failed.
    private struct Nodes {
        var revisions: [PhotoUID: SDKRevisionUid] = [:]
        var failures: [PhotoUID: String] = [:]
    }

    private static func activeRevisions(
        of uids: [PhotoUID], client: any SDKThumbnailClient
    ) async throws -> Nodes {
        do {
            return Nodes(revisions: try await readNodes(uids, client: client))
        } catch {
            if SDKNodeRead.isCancellation(error) || uids.count < 2 { throw error }
            return try await readNodesOneByOne(uids, client: client, batchError: error)
        }
    }

    private static func readNodesOneByOne(
        _ uids: [PhotoUID], client: any SDKThumbnailClient, batchError: any Error
    ) async throws -> Nodes {
        let outcomes = try await BoundedConcurrency.throwingMap(uids, limit: isolatedReadLimit) {
            uid -> (PhotoUID, [PhotoUID: SDKRevisionUid]?, String) in
            do {
                return (uid, try await readNodes([uid], client: client), "")
            } catch {
                if SDKNodeRead.isCancellation(error) { throw error }
                return (uid, nil, error.localizedDescription)
            }
        }
        guard outcomes.contains(where: { $0.1 != nil }) else { throw batchError }
        var nodes = Nodes()
        for (uid, revisions, reason) in outcomes {
            if let revisions {
                nodes.revisions.merge(revisions) { first, _ in first }
            } else {
                nodes.failures[uid] = reason
            }
        }
        return nodes
    }

    /// One node read. Only nodes of the requested photos count.
    private static func readNodes(
        _ uids: [PhotoUID], client: any SDKThumbnailClient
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
            let uid = PhotoUID(volumeID: found.uid.volumeID, nodeID: found.uid.nodeID)
            if uids.contains(uid) { revisions[uid] = found.revision }
        }
        return revisions
    }
}
