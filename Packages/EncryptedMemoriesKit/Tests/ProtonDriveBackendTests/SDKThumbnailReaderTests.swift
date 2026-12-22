import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

/// The thumbnail download of the SDK names the revision of a photo, so the reader reads the active revision of each
/// photo first. One batch is one node read and one download. The SDK answers each photo on its own, so a bad photo
/// stays a problem of that photo. A failure of the connection is never a problem of a photo: it ends the read, and the
/// feed asks again later.
@Suite struct SDKThumbnailReaderTests {
    private let first = PhotoUID(volumeID: "volume", nodeID: "first")
    private let second = PhotoUID(volumeID: "volume", nodeID: "second")
    private let bad = PhotoUID(volumeID: "volume", nodeID: "bad")
    private let unauthorized = PhotoUID(volumeID: "volume", nodeID: "unauthorized")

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

    /// The SDK reports a node that it does not find as missing. The photo gets the answer `notFound`, so the feed
    /// stops asking for it.
    @Test func aPhotoWithoutANodeIsRefusedAsNotFoundAndIsNotDownloaded() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [second: node(second, revision: "r2")], thumbnails: thumbnails((second, "r2", Data([2]))))
        let answers = try await read([first, second], client: client)

        #expect(answers[first] == .notFound)
        #expect(answers[second] == .data(Data([2])))
        #expect(await client.downloads.map { $0.map(\.sdkCompatibleIdentifier) } == [["volume~second~r2"]])

        let none = FakeSDKThumbnailClient(nodes: [:], thumbnails: [:])
        #expect(try await read([first], client: none) == [first: .notFound])
        #expect(await none.downloads.isEmpty)
    }

    /// The viewer tells a gone photo from a photo without a thumbnail: only the first cannot be streamed either.
    @Test func theSingleReadNamesAGonePhotoAndNoOtherRefusal() async throws {
        let none = FakeSDKThumbnailClient(nodes: [:], thumbnails: [:])
        await #expect(throws: PhotoNodeNotFoundError.self) {
            _ = try await SDKThumbnailReader.readOne(first, type: .preview, client: none)
        }

        var scripted = thumbnails((second, "r2", Data([2])))
        scripted[revision(first, "r1").sdkCompatibleIdentifier] = .failure("ThumbnailNotFound")
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")], thumbnails: scripted)
        let refusal = await #expect(throws: CocoaError.self) {
            _ = try await SDKThumbnailReader.readOne(first, type: .preview, client: client)
        }
        #expect(refusal?.code == .fileReadUnknown)
        #expect(try await SDKThumbnailReader.readOne(second, type: .preview, client: client) == Data([2]))
    }

    /// The SDK answers a photo whose own node read fails (for example a missing key) with the error of that photo. Its
    /// neighbours still get their thumbnails, and the bad photo gets its own refusal.
    @Test func aPhotoWhoseNodeReadFailsDoesNotFailItsNeighbours() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1])), (second, "r2", Data([2]))),
            nodeFailures: [bad: FakeSDKThumbnailClient.nodeError])
        let answers = try await read([first, bad, second], client: client)

        #expect(answers[first] == .data(Data([1])))
        #expect(answers[second] == .data(Data([2])))
        // The refusal names the failure of that photo. It is not the refusal of a photo that is gone.
        #expect(reason(answers[bad]) != nil && answers[bad] != .notFound)
        #expect(await client.nodeReads.count == 1)
        let downloads = await client.downloads.map { Set($0.map(\.sdkCompatibleIdentifier)) }
        #expect(downloads == [["volume~first~r1", "volume~second~r2"]])
    }

    /// A failure of the connection says nothing about a photo. A node read that fails with it ends the read, and no
    /// photo gets an answer.
    @Test func aNodeReadThatFailsOnTheNetworkRefusesNoPhoto() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1")], thumbnails: thumbnails((first, "r1", Data([1]))),
            readFailure: URLError(.notConnectedToInternet))
        let answers = ThumbnailAnswerBox()
        await #expect(throws: URLError.self) {
            try await SDKThumbnailReader.read([first, second], type: .thumbnail, client: client) { answers.set($0, $1) }
        }
        #expect(answers.all.isEmpty)
        #expect(await client.nodeReads.count == 1)
        #expect(await client.downloads.isEmpty)
    }

    /// Refused credentials are an error of the session, not of one photo, also when the SDK reports them for one node:
    /// HTTP 401 of the API, and a transport that fails its authentication. The error ends the read in a batch of one
    /// photo and of three photos, also after a photo that was found or refused. No photo gets an answer. A 403 answer
    /// stays the refusal of its photo.
    @Test func anErrorOfTheSessionEndsTheReadAndRefusesNoPhoto() async throws {
        let errors: [ProtonDriveSDKError] = [
            ProtonFailureTestFixture.api(httpCode: 401, wrapped: false),
            ProtonFailureTestFixture.api(httpCode: 401, wrapped: true),
            ProtonFailureTestFixture.api(httpCode: nil, wrapped: false, httpTransport: true),
        ]
        for error in errors {
            for batch in [[unauthorized], [first, unauthorized, second], [first, bad, unauthorized]] {
                let client = FakeSDKThumbnailClient(
                    nodes: [first: node(first, revision: "r1")], thumbnails: [:],
                    nodeFailures: [bad: FakeSDKThumbnailClient.nodeError, unauthorized: error])
                let answers = ThumbnailAnswerBox()
                await #expect(throws: ProtonDriveSDKError.self) {
                    try await SDKThumbnailReader.read(batch, type: .thumbnail, client: client) {
                        answers.set($0, $1)
                    }
                }
                #expect(answers.all.isEmpty, "\(batch.count) photos, no photo may get an answer")
                #expect(await client.downloads.isEmpty)
            }
        }
        let forbidden = FakeSDKThumbnailClient(
            nodes: [:], thumbnails: [:],
            nodeFailures: [unauthorized: ProtonFailureTestFixture.api(httpCode: 403, wrapped: false)])
        let refusal = try await read([unauthorized], client: forbidden)
        #expect(reason(refusal[unauthorized]) != nil)
    }

    @Test func cancelingTheNodeReadEndsTheBatch() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1]))), readFailure: CancellationError())
        await #expect(throws: CancellationError.self) { _ = try await read([first, second], client: client) }
        #expect(await client.nodeReads.count == 1)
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

    @Test func requestAndSessionFailuresOfRevisionsKeepSuccessfulSiblings() async {
        let errors = [
            ProtonFailureTestFixture.api(httpCode: 503, wrapped: true),
            ProtonFailureTestFixture.api(httpCode: 401, wrapped: false),
            ProtonDriveSDKError(protoError: ProtonFailureTestFixture.wrapped(ProtonFailureTestFixture.cancelled)),
        ]
        for error in errors {
            let client = FakeSDKThumbnailClient(
                nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
                thumbnails: ["volume~first~r1": .sdkFailure(error), "volume~second~r2": .success(Data([2]))])
            let answers = ThumbnailAnswerBox()
            await #expect(throws: ProtonDriveSDKError.self) {
                try await SDKThumbnailReader.read([first, second], type: .thumbnail, client: client) {
                    answers.set($0, $1)
                }
            }
            #expect(answers.all == [second: .data(Data([2]))])
            #expect(await client.downloads.count == 1)
        }
    }

    @Test func permanentRevisionErrorsRemainItemRefusalsInAMixedBatch() async {
        let missingKey = ProtonDriveSDKError(
            protoError: .with {
                $0.type = "fixture-key"
                $0.message = "missing key"
                $0.domain = .cryptography
            })
        let permanent =
            [403, 404, 409].map { ProtonFailureTestFixture.api(httpCode: $0, wrapped: true) } + [missingKey]
        let temporary = ProtonFailureTestFixture.api(httpCode: 503, wrapped: true)
        let third = PhotoUID(volumeID: "volume", nodeID: "third")
        for error in permanent {
            let client = FakeSDKThumbnailClient(
                nodes: [
                    first: node(first, revision: "r1"), second: node(second, revision: "r2"),
                    third: node(third, revision: "r3"),
                ],
                thumbnails: [
                    "volume~first~r1": .sdkFailure(error), "volume~second~r2": .sdkFailure(temporary),
                    "volume~third~r3": .success(Data([3])),
                ])
            let answers = ThumbnailAnswerBox()
            await #expect(throws: ProtonDriveSDKError.self) {
                try await SDKThumbnailReader.read([first, second, third], type: .thumbnail, client: client) {
                    answers.set($0, $1)
                }
            }
            #expect(answers.all == [first: .unavailable(error.localizedDescription), third: .data(Data([3]))])
            #expect(await client.downloads.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func cancellationAtTheDownloadBoundaryThrows(afterDownload: Bool) async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1")], thumbnails: thumbnails((first, "r1", Data([1]))))
        let task = Task {
            try await SDKThumbnailReader.read(
                afterDownload ? [first] : [first, second], type: .thumbnail, client: client
            ) {
                _, answer in
                switch answer {
                case .data where afterDownload, .notFound where !afterDownload:
                    withUnsafeCurrentTask { $0?.cancel() }
                default:
                    break
                }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await client.downloads.count == (afterDownload ? 1 : 0))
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
        case sdkFailure(ProtonDriveSDKError)
    }

    private let nodes: [PhotoUID: DriveNode]
    private let thumbnails: [String: Scripted]
    /// The node read answers these photos with the error of the photo.
    private let nodeFailures: [PhotoUID: ProtonDriveSDKError]
    /// The node read fails as a whole with this error.
    private let readFailure: (any Error)?
    /// Nodes that every node read delivers in addition to the requested ones.
    private let alsoDeliversNodes: [PhotoUID]
    /// Answers that the download gives in addition to the requested revisions.
    private let alsoAnswers: [(SDKRevisionUid, Scripted)]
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
        nodes: [PhotoUID: DriveNode], thumbnails: [String: Scripted],
        nodeFailures: [PhotoUID: ProtonDriveSDKError] = [:], readFailure: (any Error)? = nil,
        alsoDeliversNodes: [PhotoUID] = [], alsoAnswers: [(SDKRevisionUid, Scripted)] = []
    ) {
        self.nodes = nodes
        self.thumbnails = thumbnails
        self.nodeFailures = nodeFailures
        self.readFailure = readFailure
        self.alsoDeliversNodes = alsoDeliversNodes
        self.alsoAnswers = alsoAnswers
    }

    /// The error of one node: its key cannot be read. It says nothing about the connection.
    static let nodeError = ProtonDriveSDKError(
        protoError: Proton_Drive_Sdk_Error.with {
            $0.type = "fixture-node"
            $0.domain = .cryptography
            $0.message = "No album node passphrase decryption key found"
        })

    func failStream() { streamFails = true }
    func holdDownload() { holdsDownload = true }

    func waitUntilDownloadStarted() async {
        if startedAlready { return }
        await withCheckedContinuation { downloadStarted = $0 }
    }

    /// One answer for each requested node, as the SDK gives: the node, the error of the node, or a missing node.
    func enumerateNodes(
        nodeUids: [SDKNodeUid], cancellationToken: UUID, onNodeEnumerated: @escaping NodeCallback
    ) async throws {
        nodeReads.append(nodeUids.map(\.sdkCompatibleIdentifier))
        if let readFailure { throw readFailure }
        for uid in nodeUids + alsoDeliversNodes.map({ SDKNodeUid(volumeID: $0.volumeID, nodeID: $0.nodeID) }) {
            let photo = PhotoUID(volumeID: uid.volumeID, nodeID: uid.nodeID)
            if let error = nodeFailures[photo] {
                onNodeEnumerated(.success(.failure(uid: uid, error: error)))
            } else if let node = nodes[photo] {
                onNodeEnumerated(.success(.success(uid: uid, value: node)))
            } else {
                onNodeEnumerated(.success(.failure(uid: uid, error: ProtonFailureTestFixture.notFound(uid))))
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
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { downloadHeld = $0 }
            } onCancel: {
                Task { await self.cancelDownload(cancellationToken) }
            }
        }
        let answered = revisionUids.map { ($0, thumbnails[$0.sdkCompatibleIdentifier]) } + alsoAnswers.map { ($0, $1) }
        for (revision, scripted) in answered {
            switch scripted {
            case .success(let data):
                onThumbnailDownloaded(.success(.success(uid: revision, value: data)))
            case .failure(let message):
                // The SDK's test initializer exists in debug builds only; a release build has just the public one.
                let failure = ProtonDriveSDKError(interopError: .wrongResult(message: message))
                onThumbnailDownloaded(.success(.failure(uid: revision, error: failure)))
            case .sdkFailure(let failure):
                onThumbnailDownloaded(.success(.failure(uid: revision, error: failure)))
            case nil:
                break
            }
        }
        if streamFails { onThumbnailDownloaded(.failure(URLError(.networkConnectionLost))) }
    }

    func cancelPhotoThumbnailsDownload(cancellationToken: UUID) async throws {
        cancelDownload(cancellationToken, resumeDownload: false)
    }

    private func cancelDownload(_ cancellationToken: UUID, resumeDownload: Bool = true) {
        cancelledDownloadTokens.append(cancellationToken)
        guard resumeDownload else { return }
        downloadHeld?.resume(throwing: CancellationError())
        downloadHeld = nil
    }
}
