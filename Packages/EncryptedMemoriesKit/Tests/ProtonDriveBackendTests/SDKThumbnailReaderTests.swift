import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

/// The thumbnail download of the SDK names the revision of a photo, so the reader reads the active revision of each
/// photo first. One batch is one node read and one download, as before. The native node read ends at the first photo
/// whose own read fails, so the reader reads the photos one by one then, and a bad photo stays a problem of that photo.
@Suite struct SDKThumbnailReaderTests {
    private let first = PhotoUID(volumeID: "volume", nodeID: "first")
    private let second = PhotoUID(volumeID: "volume", nodeID: "second")
    private let bad = PhotoUID(volumeID: "volume", nodeID: "bad")
    private let otherBad = PhotoUID(volumeID: "volume", nodeID: "other-bad")

    private func revision(_ uid: PhotoUID, _ id: String) -> SDKRevisionUid {
        SDKRevisionUid(volumeID: uid.volumeID, nodeID: uid.nodeID, revisionID: id)
    }

    private func node(_ uid: PhotoUID, revision id: String) -> DriveNode {
        .photo(photoNode(id: uid.nodeID, albumIDs: [], volumeID: uid.volumeID, revisionID: id))
    }

    private func thumbnails(_ pairs: (PhotoUID, String, Data)...) -> [String: FakeSDKThumbnailClient.Scripted] {
        Dictionary(
            uniqueKeysWithValues: pairs.map { (revision($0.0, $0.1).sdkCompatibleIdentifier, .success($0.2)) })
    }

    private func read(
        _ uids: [PhotoUID], client: FakeSDKThumbnailClient
    ) async throws -> [PhotoUID: SDKThumbnailAnswer] {
        let answers = ThumbnailAnswerBox()
        try await SDKThumbnailReader.read(uids, type: .thumbnail, client: client) { answers.set($0, $1) }
        return answers.all
    }

    private func reason(_ answer: SDKThumbnailAnswer?) -> String? {
        guard case .unavailable(let reason)? = answer else { return nil }
        return reason
    }

    @Test func downloadsTheActiveRevisionOfEachPhotoWithOneReadAndOneDownload() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1])), (second, "r2", Data([2]))))
        let answers = try await read([first, second], client: client)

        #expect(answers[first] == .data(Data([1])))
        #expect(answers[second] == .data(Data([2])))
        #expect(await client.nodeReads == [["volume~first", "volume~second"]])
        let downloads = await client.downloads.map { $0.map(\.sdkCompatibleIdentifier) }
        #expect(downloads == [["volume~first~r1", "volume~second~r2"]])
    }

    @Test func aThumbnailThatTheServerCannotFindIsAnAnswerOfThatPhotoOnly() async throws {
        var scripted = thumbnails((second, "r2", Data([2])))
        scripted[revision(first, "r1").sdkCompatibleIdentifier] = .failure("ThumbnailNotFound")
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")], thumbnails: scripted)
        let answers = try await read([first, second], client: client)

        #expect(reason(answers[first])?.contains("ThumbnailNotFound") == true)
        #expect(answers[second] == .data(Data([2])))
    }

    /// The native read skips a node that it does not find. The photo gets the refusal "not found", so the feed
    /// stops asking for it, as it did when the native thumbnail call gave that answer.
    @Test func aPhotoWithoutANodeIsRefusedAsNotFoundAndIsNotDownloaded() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [second: node(second, revision: "r2")], thumbnails: thumbnails((second, "r2", Data([2]))))
        let answers = try await read([first, second], client: client)

        #expect(answers[first] == .unavailable("not found"))
        #expect(answers[second] == .data(Data([2])))
        #expect(await client.downloads.map { $0.map(\.sdkCompatibleIdentifier) } == [["volume~second~r2"]])

        let none = FakeSDKThumbnailClient(nodes: [:], thumbnails: [:])
        #expect(try await read([first], client: none) == [first: .unavailable("not found")])
        #expect(await none.downloads.isEmpty)
    }

    /// One photo whose own node read fails ends the native read of the whole batch. Its neighbours still get their
    /// thumbnails, and the bad photo gets its own refusal.
    @Test func aPhotoWhoseNodeReadFailsDoesNotFailItsNeighbours() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1])), (second, "r2", Data([2]))), failingNodes: [bad])
        let answers = try await read([first, bad, second], client: client)

        #expect(answers[first] == .data(Data([1])))
        #expect(answers[second] == .data(Data([2])))
        // The refusal names the failure of that photo. It is not the refusal of a photo that is gone.
        #expect(reason(answers[bad]) != nil)
        #expect(reason(answers[bad]) != "not found")
        // One read of the batch, then one read for each photo, and one download for the two good photos.
        let reads = await client.nodeReads
        #expect(reads.first == ["volume~first", "volume~bad", "volume~second"])
        #expect(Set(reads.dropFirst().map { $0.joined() }) == ["volume~first", "volume~bad", "volume~second"])
        #expect(reads.dropFirst().allSatisfy { $0.count == 1 })
        let downloads = await client.downloads.map { Set($0.map(\.sdkCompatibleIdentifier)) }
        #expect(downloads == [["volume~first~r1", "volume~second~r2"]])
    }

    /// When no photo of the batch can be read, nothing tells that the problem is one photo. The batch fails.
    @Test func aBatchWhoseEveryNodeReadFailsFailsAsABatch() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [:], thumbnails: [:], failingNodes: [bad, otherBad])
        await #expect(throws: (any Error).self) { _ = try await read([bad, otherBad], client: client) }
        #expect(await client.downloads.isEmpty)

        let single = FakeSDKThumbnailClient(nodes: [:], thumbnails: [:], failingNodes: [bad])
        await #expect(throws: (any Error).self) { _ = try await read([bad], client: single) }
        #expect(await single.nodeReads.count == 1)
    }

    @Test func cancelingTheNodeReadEndsTheBatchWithoutReadingPhotosOneByOne() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1]))))
        await client.cancelNodeRead()
        await #expect(throws: CancellationError.self) { _ = try await read([first, second], client: client) }
        #expect(await client.nodeReads.count == 1)
        #expect(await client.downloads.isEmpty)
    }

    /// The batch fails for another reason than cancellation, and the read of one photo is cancelled. The whole batch
    /// ends then, and no other photo gets an answer as if only that photo had failed.
    @Test func cancelingTheReadOfOnePhotoEndsTheBatch() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1]))), cancellingNodes: [second])
        let answers = ThumbnailAnswerBox()
        await #expect(throws: CancellationError.self) {
            try await SDKThumbnailReader.read([first, second], type: .thumbnail, client: client) {
                answers.set($0, $1)
            }
        }
        #expect(answers.all.isEmpty)
        #expect(await client.downloads.isEmpty)
    }

    @Test func aFailureOfTheWholeStreamEndsTheReadAfterTheAnswersBeforeIt() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1]))))
        await client.failStream()
        let answers = ThumbnailAnswerBox()
        await #expect(throws: URLError.self) {
            try await SDKThumbnailReader.read([first, second], type: .thumbnail, client: client) {
                answers.set($0, $1)
            }
        }
        #expect(answers.all == [first: .data(Data([1]))])
    }

    /// The node read can deliver a node that the caller did not ask for, and the download can answer for a revision
    /// that the reader did not ask for: the other revision of a requested photo, or a photo that nobody requested.
    /// None of these answers belongs under a requested photo.
    @Test func answersOfNodesAndRevisionsThatWereNotRequestedAreDropped() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1])), (second, "r2", Data([2]))),
            alsoDeliversNodes: [second],
            alsoAnswers: [(revision(second, "r2"), .success(Data([2]))), (revision(first, "r0"), .success(Data([9])))])
        let answers = try await read([first], client: client)

        #expect(answers == [first: .data(Data([1]))])
        #expect(await client.downloads.map { $0.map(\.sdkCompatibleIdentifier) } == [["volume~first~r1"]])
    }

    @Test func cancelingTheReadCancelsTheDownloadWithItsOwnToken() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1")], thumbnails: thumbnails((first, "r1", Data([1]))))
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
    /// A node read that asks for one of these photos fails, as the native read does for a photo that it cannot read.
    private let failingNodes: Set<PhotoUID>
    /// The read of such a photo alone is cancelled. A read of it together with other photos fails.
    private let cancellingNodes: Set<PhotoUID>
    /// Nodes that every node read delivers in addition to the requested ones.
    private let alsoDeliversNodes: [PhotoUID]
    /// Answers that the download gives in addition to the requested revisions.
    private let alsoAnswers: [(SDKRevisionUid, Scripted)]
    private var nodeReadIsCancelled = false
    private var streamFails = false
    private var holdsDownload = false
    private var downloadStarted: CheckedContinuation<Void, Never>?
    private var downloadHeld: CheckedContinuation<Void, any Error>?
    private var startedAlready = false
    private(set) var nodeReads: [[String]] = []
    private(set) var downloads: [[SDKRevisionUid]] = []
    private(set) var downloadTokens: [UUID] = []
    private(set) var cancelledDownloadTokens: [UUID] = []

    init(
        nodes: [PhotoUID: DriveNode], thumbnails: [String: Scripted], failingNodes: Set<PhotoUID> = [],
        cancellingNodes: Set<PhotoUID> = [], alsoDeliversNodes: [PhotoUID] = [],
        alsoAnswers: [(SDKRevisionUid, Scripted)] = []
    ) {
        self.nodes = nodes
        self.thumbnails = thumbnails
        self.failingNodes = failingNodes
        self.cancellingNodes = cancellingNodes
        self.alsoDeliversNodes = alsoDeliversNodes
        self.alsoAnswers = alsoAnswers
    }

    func cancelNodeRead() { nodeReadIsCancelled = true }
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
        if nodeReadIsCancelled { throw CancellationError() }
        let requested = nodeUids.map { PhotoUID(volumeID: $0.volumeID, nodeID: $0.nodeID) }
        if requested.contains(where: failingNodes.contains) { throw URLError(.notConnectedToInternet) }
        if requested.contains(where: cancellingNodes.contains) {
            if requested.count == 1 { throw CancellationError() }
            throw URLError(.notConnectedToInternet)
        }
        for uid in requested + alsoDeliversNodes {
            if let node = nodes[uid] { onNodeEnumerated(.success(node)) }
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
        let answered = revisionUids.map { ($0, thumbnails[$0.sdkCompatibleIdentifier]) } + alsoAnswers.map { ($0, $1) }
        for (revision, scripted) in answered {
            switch scripted {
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
