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
/// read for the batch, and then starts one download for the revisions that it found. The SDK answers each photo of
/// either call on its own, so a bad photo never fails its neighbours:
/// - A photo that the node read reports as missing is gone. It gets the answer `notFound` and no download.
/// - The rule for every answer: an error of the request or the session ends the read with that error and refuses no
///   photo, because the same read can succeed later and the feed asks again after its backoff; an error that names one
///   photo refuses that photo. The SDK reports an error of the connection as the error of one node when it happens
///   while it reads that node. `ProtonFailureClassifier.isRequestLevelFailure` states which errors belong to the
///   request or the session (the connection, a temporary answer, refused credentials). Cancellation ends the read at
///   once.
/// - A node or an answer for a revision that the reader did not ask for is dropped.
/// - A request or session error inside a revision result is reported as a batch failure, while successful revisions
///   still deliver their data. A failure of either whole call also ends the read with that error.
enum SDKThumbnailReader {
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
                    guard let uid = photoByRevision[item.uid.sdkCompatibleIdentifier] else { return }
                    switch item {
                    case .success(_, let data): onAnswer(uid, .data(data))
                    case .failure(_, let error) where endsTheRead(error): streamFailure.receive(.failure(error))
                    case .failure(_, let error): onAnswer(uid, .unavailable(error.localizedDescription))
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

    /// The active revision of each requested photo that the node read found, and the reason for each photo whose own
    /// node read failed.
    private struct Nodes {
        var revisions: [PhotoUID: SDKRevisionUid] = [:]
        var failures: [PhotoUID: String] = [:]
    }

    private static func activeRevisions(
        of uids: [PhotoUID], client: any SDKThumbnailClient
    ) async throws -> Nodes {
        let collector = SDKEnumerationCollector<IdentifiedResult<SDKNodeUid, DriveNode>>()
        try await SDKCancellableOperation.run { token in
            try await client.enumerateNodes(
                nodeUids: uids.map { SDKNodeUid(volumeID: $0.volumeID, nodeID: $0.nodeID) },
                cancellationToken: token,
                onNodeEnumerated: { collector.receive($0) })
        } cancel: { token in
            try? await client.cancelEnumerateNodes(cancellationToken: token)
        }
        let requested = Set(uids)
        var nodes = Nodes()
        for answer in try collector.collected() {
            let uid = PhotoUID(volumeID: answer.uid.volumeID, nodeID: answer.uid.nodeID)
            guard requested.contains(uid) else { continue }
            switch answer {
            case .success(_, .photo(let node)): nodes.revisions[uid] = node.activeRevision.uid
            case .success(_, .file(let node)): nodes.revisions[uid] = node.activeRevision.uid
            case .success(_, .folder), .success(_, .album): continue
            case .failure(_, let error) where SDKNodeRead.isMissing(error): continue
            case .failure(_, let error) where endsTheRead(error): throw error
            case .failure(_, let error): nodes.failures[uid] = error.localizedDescription
            }
        }
        return nodes
    }

    /// Cancellation, and an error of the request or the session, end the read. Neither says anything about one photo.
    private static func endsTheRead(_ error: any Error) -> Bool {
        SDKNodeRead.isCancellation(error) || ProtonFailureClassifier.isRequestLevelFailure(error)
    }
}
