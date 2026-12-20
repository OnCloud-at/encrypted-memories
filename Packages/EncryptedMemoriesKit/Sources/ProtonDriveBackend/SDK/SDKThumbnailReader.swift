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
}

extension EncryptedMemoriesClient: SDKThumbnailClient {}

/// What the SDK answered for one photo.
enum SDKThumbnailAnswer: Equatable, Sendable {
    case data(Data)
    /// The photo has no thumbnail for good: the SDK has none, cannot decrypt it, or cannot read the photo itself (for
    /// example a missing key). The caller stops asking for it until the next reload, so a failure of the connection is
    /// never this answer. The reason is short, and it can name a node.
    case unavailable(String)
    /// The node read does not deliver the photo: the library no longer holds it. No download ran for it. The feed
    /// stops asking for it like for any `unavailable` photo (its refusal text is ``SDKThumbnailReader/notFoundReason``).
    case notFound
}

private final class SDKThumbnailAnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: SDKThumbnailAnswer?
    var value: SDKThumbnailAnswer? { lock.withLock { answer } }
    func set(_ received: SDKThumbnailAnswer) { lock.withLock { answer = received } }
}

/// Reads thumbnails and previews by the active revision of each photo.
///
/// The SDK downloads a thumbnail by revision. The reader asks for the active revision of every photo with one node
/// read for the batch, and then starts one download for the revisions that it found:
/// - A photo that the node read does not deliver is gone. It gets the answer `notFound` and no download.
/// - The native node read ends at the first photo whose own read fails (for example a missing key). When that
///   failure is no cancellation and no error of the request or the session, the reader keeps the nodes that the read
///   delivered before the failure and reads each other photo on its own, so that photo gets its own refusal and its
///   neighbours keep their thumbnails. When every photo fails its own read, each one gets its own refusal.
/// - The rule for every read: an error of the request or the session ends the read with that error and refuses no
///   photo, because the same read can succeed later and the feed asks again after its backoff; an error that names one
///   node refuses that photo. `ProtonFailureClassifier.isRequestLevelFailure` states which errors belong to the
///   request or the session (the connection, a temporary answer, refused credentials). The reader skips the single
///   reads when the read of the batch fails that way. Cancellation ends the read at once.
/// - A node or an answer for a revision that the reader did not ask for is dropped.
/// - A request or session error inside a revision result is reported as a batch failure, while successful revisions
///   still deliver their data. A failure of the whole download stream also ends the read with that error.
enum SDKThumbnailReader {
    /// The most node reads that run at once when the reader reads the photos of a failed batch one by one.
    private static let isolatedReadLimit = 4

    /// The refusal text that the feed records for a photo that the node read does not deliver.
    static let notFoundReason = "not found"

    /// The thumbnail of one photo. Throws ``PhotoNodeNotFoundError`` when the node read does not deliver the photo, and
    /// a file error for every other refusal, so that a caller can tell a gone photo from a photo without a thumbnail.
    static func readOne(
        _ uid: PhotoUID,
        type: ThumbnailData.ThumbnailType,
        client: any SDKThumbnailClient
    ) async throws -> Data {
        let answer = SDKThumbnailAnswerBox()
        try await read([uid], type: type, client: client) { _, received in answer.set(received) }
        switch answer.value {
        case .data(let data)?: return data
        case .notFound?: throw PhotoNodeNotFoundError()
        default: throw CocoaError(.fileReadUnknown)
        }
    }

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
                onAnswer(uid, .notFound)
            }
        }
        let revisionUids = requested.compactMap { nodes.revisions[$0] }
        guard !revisionUids.isEmpty else { return }
        let photoByRevision = Dictionary(
            nodes.revisions.map { ($0.value.sdkCompatibleIdentifier, $0.key) }, uniquingKeysWith: { first, _ in first })
        let streamFailure = SDKEnumerationCollector<Void>()
        // The SDK joins native cancellation before the download returns.
        try Task.checkCancellation()
        try await client.downloadThumbnails(
            revisionUids: revisionUids,
            type: type,
            cancellationToken: UUID(),
            onThumbnailDownloaded: { result in
                switch result {
                case .success(let item?):
                    guard let uid = photoByRevision[item.revisionUid.sdkCompatibleIdentifier] else { return }
                    switch item.result {
                    case .success(let data): onAnswer(uid, .data(data))
                    case .failure(let error) where endsTheRead(error): streamFailure.receive(.failure(error))
                    case .failure(let error): onAnswer(uid, .unavailable(error.localizedDescription))
                    }
                case .success(nil):
                    break
                case .failure(let error):
                    streamFailure.receive(.failure(error))
                }
            }
        )
        try Task.checkCancellation()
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
        let batch = await readNodes(uids, client: client)
        guard let error = batch.failure else { return Nodes(revisions: batch.revisions) }
        if endsTheRead(error) { throw error }
        // One photo: this failure is the failure of that photo.
        if uids.count == 1, let only = uids.first {
            return Nodes(failures: [only: error.localizedDescription])
        }
        // A node that the read delivered before the failure is a complete answer. Only the other photos need a read.
        var nodes = try await readNodesOneByOne(uids.filter { batch.revisions[$0] == nil }, client: client)
        nodes.revisions.merge(batch.revisions) { first, _ in first }
        return nodes
    }

    /// Cancellation, and an error of the request or the session, end the read. Neither says anything about one photo.
    private static func endsTheRead(_ error: any Error) -> Bool {
        SDKNodeRead.isCancellation(error) || ProtonFailureClassifier.isRequestLevelFailure(error)
    }

    private static func readNodesOneByOne(
        _ uids: [PhotoUID], client: any SDKThumbnailClient
    ) async throws -> Nodes {
        let outcomes = try await BoundedConcurrency.throwingMap(uids, limit: isolatedReadLimit) {
            uid -> (PhotoUID, [PhotoUID: SDKRevisionUid]?, String) in
            let read = await readNodes([uid], client: client)
            if let error = read.failure {
                if endsTheRead(error) { throw error }
                return (uid, nil, error.localizedDescription)
            }
            return (uid, read.revisions, "")
        }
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

    /// One node read. Only nodes of the requested photos count. The revisions are the nodes that arrived before the read
    /// failed, if it failed; a caller that does not use them treats the failure as the failure of the whole read.
    private static func readNodes(
        _ uids: [PhotoUID], client: any SDKThumbnailClient
    ) async -> (revisions: [PhotoUID: SDKRevisionUid], failure: (any Error)?) {
        let collector = SDKEnumerationCollector<DriveNode>()
        var failure: (any Error)?
        do {
            try await SDKCancellableOperation.run { token in
                try await client.enumerateNodes(
                    nodeUids: uids.map { SDKNodeUid(volumeID: $0.volumeID, nodeID: $0.nodeID) },
                    cancellationToken: token,
                    onNodeEnumerated: { collector.receive($0) })
            } cancel: { token in
                try? await client.cancelEnumerateNodes(cancellationToken: token)
            }
        } catch {
            failure = error
        }
        let received = collector.snapshot()
        let requested = Set(uids)
        var revisions: [PhotoUID: SDKRevisionUid] = [:]
        for node in received.elements {
            let found: (uid: SDKNodeUid, revision: SDKRevisionUid)
            switch node {
            case .photo(let node): found = (node.uid, node.activeRevision.uid)
            case .file(let node): found = (node.uid, node.activeRevision.uid)
            case .folder, .album: continue
            }
            let uid = PhotoUID(volumeID: found.uid.volumeID, nodeID: found.uid.nodeID)
            if requested.contains(uid) { revisions[uid] = found.revision }
        }
        return (revisions, failure ?? received.failure)
    }
}
