import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

/// The thumbnail download of the SDK names the revision of a photo, so the reader reads the active revision of each
/// photo first. One batch is one node read and one download, as before.
@Suite struct SDKThumbnailReaderTests {
    private let first = PhotoUID(volumeID: "volume", nodeID: "first")
    private let second = PhotoUID(volumeID: "volume", nodeID: "second")

    private func revision(_ uid: PhotoUID, _ id: String) -> SDKRevisionUid {
        SDKRevisionUid(volumeID: uid.volumeID, nodeID: uid.nodeID, revisionID: id)
    }

    private func node(_ uid: PhotoUID, revision id: String) -> DriveNode {
        .photo(photoNode(id: uid.nodeID, albumIDs: [], volumeID: uid.volumeID, revisionID: id))
    }

    private func read(
        _ uids: [PhotoUID], client: FakeSDKThumbnailClient
    ) async throws -> [PhotoUID: SDKThumbnailAnswer] {
        let answers = ThumbnailAnswerBox()
        try await SDKThumbnailReader.read(uids, type: .thumbnail, client: client) { answers.set($0, $1) }
        return answers.all
    }

    @Test func downloadsTheActiveRevisionOfEachPhotoWithOneReadAndOneDownload() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: [
                revision(first, "r1").sdkCompatibleIdentifier: .success(Data([1])),
                revision(second, "r2").sdkCompatibleIdentifier: .success(Data([2])),
            ])
        let answers = try await read([first, second], client: client)

        #expect(answers[first] == .data(Data([1])))
        #expect(answers[second] == .data(Data([2])))
        #expect(await client.nodeReads == [["volume~first", "volume~second"]])
        let downloads = await client.downloads.map { $0.map(\.sdkCompatibleIdentifier) }
        #expect(downloads == [["volume~first~r1", "volume~second~r2"]])
    }

    @Test func aThumbnailThatTheServerCannotFindIsAnAnswerOfThatPhotoOnly() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: [
                revision(first, "r1").sdkCompatibleIdentifier: .failure("ThumbnailNotFound"),
                revision(second, "r2").sdkCompatibleIdentifier: .success(Data([2])),
            ])
        let answers = try await read([first, second], client: client)

        guard case .unavailable(let reason)? = answers[first] else {
            Issue.record("the missing thumbnail must be an answer of its photo")
            return
        }
        #expect(reason.contains("ThumbnailNotFound"))
        #expect(answers[second] == .data(Data([2])))
    }

    @Test func aPhotoWithoutANodeIsNotDownloadedAndGetsNoAnswer() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [second: node(second, revision: "r2")],
            thumbnails: [revision(second, "r2").sdkCompatibleIdentifier: .success(Data([2]))])
        let answers = try await read([first, second], client: client)

        // No answer is not a refusal: the photo stays unknown and a later batch asks again.
        #expect(answers[first] == nil)
        #expect(answers[second] == .data(Data([2])))
        #expect(await client.downloads.map { $0.map(\.sdkCompatibleIdentifier) } == [["volume~second~r2"]])

        let none = FakeSDKThumbnailClient(nodes: [:], thumbnails: [:])
        _ = try await read([first], client: none)
        #expect(await none.downloads.isEmpty)
    }

    @Test func aFailedNodeReadFailsTheBatchWithoutADownload() async throws {
        let client = FakeSDKThumbnailClient(nodes: [first: node(first, revision: "r1")], thumbnails: [:])
        await client.failNodeRead()
        await #expect(throws: (any Error).self) { _ = try await read([first], client: client) }
        #expect(await client.downloads.isEmpty)
    }

    @Test func aFailureOfTheWholeStreamEndsTheReadAfterTheAnswersBeforeIt() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: [revision(first, "r1").sdkCompatibleIdentifier: .success(Data([1]))])
        await client.failStream()
        let answers = ThumbnailAnswerBox()
        await #expect(throws: URLError.self) {
            try await SDKThumbnailReader.read([first, second], type: .thumbnail, client: client) {
                answers.set($0, $1)
            }
        }
        #expect(answers.all == [first: .data(Data([1]))])
    }

    @Test func cancelingTheReadCancelsTheDownloadWithItsOwnToken() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1")],
            thumbnails: [revision(first, "r1").sdkCompatibleIdentifier: .success(Data([1]))])
        await client.holdDownload()
        let task = Task { try await read([first], client: client) }
        await client.waitUntilDownloadStarted()
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }

        let started = try #require(await client.downloadTokens.first)
        #expect(await client.cancelledDownloadTokens == [started])
    }
}

private final class ThumbnailAnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [PhotoUID: SDKThumbnailAnswer] = [:]
    func set(_ uid: PhotoUID, _ answer: SDKThumbnailAnswer) { lock.withLock { answers[uid] = answer } }
    var all: [PhotoUID: SDKThumbnailAnswer] { lock.withLock { answers } }
}

/// The thumbnail calls of the SDK with scripted answers.
private actor FakeSDKThumbnailClient: SDKThumbnailClient {
    enum Scripted: Sendable {
        case success(Data)
        case failure(String)
    }

    private let nodes: [PhotoUID: DriveNode]
    private let thumbnails: [String: Scripted]
    private var nodeReadFails = false
    private var streamFails = false
    private var holdsDownload = false
    private var downloadStarted: CheckedContinuation<Void, Never>?
    private var downloadHeld: CheckedContinuation<Void, any Error>?
    private var startedAlready = false
    private(set) var nodeReads: [[String]] = []
    private(set) var downloads: [[SDKRevisionUid]] = []
    private(set) var downloadTokens: [UUID] = []
    private(set) var cancelledDownloadTokens: [UUID] = []

    init(nodes: [PhotoUID: DriveNode], thumbnails: [String: Scripted]) {
        self.nodes = nodes
        self.thumbnails = thumbnails
    }

    func failNodeRead() { nodeReadFails = true }
    func failStream() { streamFails = true }
    func holdDownload() { holdsDownload = true }

    func waitUntilDownloadStarted() async {
        if startedAlready { return }
        await withCheckedContinuation { downloadStarted = $0 }
    }

    func enumerateNodes(
        nodeUids: [SDKNodeUid], cancellationToken: UUID, onNodeEnumerated: @escaping NodeCallback
    ) async throws {
        nodeReads.append(nodeUids.map(\.sdkCompatibleIdentifier))
        if nodeReadFails { throw URLError(.notConnectedToInternet) }
        for uid in nodeUids {
            if let node = nodes[PhotoUID(volumeID: uid.volumeID, nodeID: uid.nodeID)] {
                onNodeEnumerated(.success(node))
            }
        }
    }

    func cancelEnumerateNodes(cancellationToken: UUID) async throws {}

    func downloadThumbnails(
        revisionUids: [SDKRevisionUid], type: ThumbnailData.ThumbnailType, cancellationToken: UUID,
        onThumbnailDownloaded: @escaping ThumbnailCallback
    ) async throws {
        downloads.append(revisionUids)
        downloadTokens.append(cancellationToken)
        startedAlready = true
        downloadStarted?.resume()
        downloadStarted = nil
        if holdsDownload {
            try await withCheckedThrowingContinuation { downloadHeld = $0 }
        }
        for revision in revisionUids {
            switch thumbnails[revision.sdkCompatibleIdentifier] {
            case .success(let data):
                onThumbnailDownloaded(
                    .success(ThumbnailDataWithId(uid: revision, successData: data, errorMessage: nil)))
            case .failure(let message):
                onThumbnailDownloaded(
                    .success(ThumbnailDataWithId(uid: revision, successData: nil, errorMessage: message)))
            case nil:
                break
            }
        }
        if streamFails { onThumbnailDownloaded(.failure(URLError(.networkConnectionLost))) }
    }

    func cancelPhotoThumbnailsDownload(cancellationToken: UUID) async throws {
        cancelledDownloadTokens.append(cancellationToken)
        downloadHeld?.resume(throwing: CancellationError())
        downloadHeld = nil
    }
}
