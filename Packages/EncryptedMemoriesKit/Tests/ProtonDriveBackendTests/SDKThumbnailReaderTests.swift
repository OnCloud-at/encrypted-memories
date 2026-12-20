import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

/// The thumbnail download of the SDK names the revision of a photo, so the reader reads the active revision of each
/// photo first. One batch is one node read and one download, as before. The native node read ends at the first photo
/// whose own read fails, so the reader reads the photos one by one then, and a bad photo stays a problem of that photo.
/// A failure of the connection is never a problem of a photo: it ends the read, and the feed asks again later.
@Suite struct SDKThumbnailReaderTests {
    private let first = PhotoUID(volumeID: "volume", nodeID: "first")
    private let second = PhotoUID(volumeID: "volume", nodeID: "second")
    private let bad = PhotoUID(volumeID: "volume", nodeID: "bad")
    private let otherBad = PhotoUID(volumeID: "volume", nodeID: "other-bad")
    private let offline = PhotoUID(volumeID: "volume", nodeID: "offline")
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

    /// The native read skips a node that it does not find. The photo gets the answer `notFound`, so the feed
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
        // One read of the batch, then one read for each photo, and one download for the two good photos.
        let reads = await client.nodeReads
        #expect(reads.first == ["volume~first", "volume~bad", "volume~second"])
        #expect(Set(reads.dropFirst().map { $0.joined() }) == ["volume~first", "volume~bad", "volume~second"])
        #expect(reads.dropFirst().allSatisfy { $0.count == 1 })
        let downloads = await client.downloads.map { Set($0.map(\.sdkCompatibleIdentifier)) }
        #expect(downloads == [["volume~first~r1", "volume~second~r2"]])
    }

    /// The native read delivers the nodes before the failing photo, through the call or through the callback. Those
    /// photos are not read again: the reads are the batch, the bad photo and the photos after it.
    @Test(arguments: [false, true])
    func nodesThatArrivedBeforeTheFailureAreNotReadAgain(failureThroughCallback: Bool) async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1"), second: node(second, revision: "r2")],
            thumbnails: thumbnails((first, "r1", Data([1])), (second, "r2", Data([2]))), failingNodes: [bad],
            deliversBeforeFailure: true, reportsFailureThroughCallback: failureThroughCallback)
        let answers = try await read([first, bad, second], client: client)

        #expect(answers[first] == .data(Data([1])))
        #expect(answers[second] == .data(Data([2])))
        #expect(reason(answers[bad]) != nil && reason(answers[bad]) != "not found")
        let reads = await client.nodeReads
        #expect(reads.first == ["volume~first", "volume~bad", "volume~second"])
        #expect(Set(reads.dropFirst().map { $0.joined() }) == ["volume~bad", "volume~second"])
        #expect(reads.count == 3)
        let downloads = await client.downloads.map { Set($0.map(\.sdkCompatibleIdentifier)) }
        #expect(downloads == [["volume~first~r1", "volume~second~r2"]])
    }

    /// Nodes that arrived before an error of the session are no answer: the error ends the read, and no photo gets an
    /// answer or a refusal.
    @Test func nodesThatArrivedBeforeAnErrorOfTheSessionAnswerNoPhoto() async throws {
        let error = ProtonFailureTestFixture.api(httpCode: 401, wrapped: false)
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1")], thumbnails: thumbnails((first, "r1", Data([1]))),
            sessionFailures: [unauthorized: error], deliversBeforeFailure: true)
        let answers = ThumbnailAnswerBox()
        await #expect(throws: ProtonDriveSDKError.self) {
            try await SDKThumbnailReader.read([first, unauthorized], type: .thumbnail, client: client) {
                answers.set($0, $1)
            }
        }
        #expect(answers.all.isEmpty)
        #expect(await client.downloads.isEmpty)
        #expect(await client.nodeReads.count == 1)
    }

    /// Every photo of the batch fails its own read with an error of that photo. Each photo gets its own refusal, so
    /// that the feed stops asking for these photos. A batch of one photo is one refusal, and its read is not repeated.
    @Test func aBatchWhoseEveryPhotoFailsItsOwnReadRefusesEachPhoto() async throws {
        let client = FakeSDKThumbnailClient(nodes: [:], thumbnails: [:], failingNodes: [bad, otherBad])
        let answers = try await read([bad, otherBad], client: client)

        #expect(reason(answers[bad]) != nil && reason(answers[otherBad]) != nil)
        #expect(await client.downloads.isEmpty)

        let single = FakeSDKThumbnailClient(nodes: [:], thumbnails: [:], failingNodes: [bad])
        let one = try await read([bad], client: single)
        #expect(reason(one[bad]) != nil && one.count == 1)
        #expect(await single.nodeReads.count == 1)
    }

    /// A failure of the connection says nothing about a photo. The batch fails with that error and the reader does
    /// not read the photos one by one: this costs one read, not one read for each photo.
    @Test func aBatchWhoseNodeReadFailsOnTheNetworkFailsWithoutReadingPhotosOneByOne() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1")], thumbnails: thumbnails((first, "r1", Data([1]))),
            offlineNodes: [offline])
        await #expect(throws: URLError.self) { _ = try await read([first, offline], client: client) }
        #expect(await client.nodeReads.count == 1)
        #expect(await client.downloads.isEmpty)

        // One photo that fails on the network is no refusal either: the error ends the read, with one node read.
        let alone = FakeSDKThumbnailClient(nodes: [:], thumbnails: [:], offlineNodes: [offline])
        let answers = ThumbnailAnswerBox()
        await #expect(throws: URLError.self) {
            try await SDKThumbnailReader.read([offline], type: .thumbnail, client: alone) { answers.set($0, $1) }
        }
        #expect(answers.all.isEmpty)
        #expect(await alone.nodeReads.count == 1)
    }

    /// Refused credentials are an error of the session, not of one photo: HTTP 401 of the API, and a transport that
    /// fails its authentication. The error ends the read in a batch of one photo, of three photos, and in a single
    /// read after a batch that failed for the error of another photo. No photo gets a refusal. A 403 answer stays the
    /// refusal of its photo.
    @Test func anErrorOfTheSessionEndsTheReadAndRefusesNoPhoto() async throws {
        let errors: [ProtonDriveSDKError] = [
            ProtonFailureTestFixture.api(httpCode: 401, wrapped: false),
            ProtonFailureTestFixture.api(httpCode: 401, wrapped: true),
            ProtonFailureTestFixture.api(httpCode: nil, wrapped: false, httpTransport: true),
        ]
        for error in errors {
            for batch in [[unauthorized], [first, unauthorized, second], [first, bad, unauthorized]] {
                let client = FakeSDKThumbnailClient(
                    nodes: [first: node(first, revision: "r1")], thumbnails: [:], failingNodes: [bad],
                    sessionFailures: [unauthorized: error])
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
        // Only the batch of one photo and the batch of three fail at the first read. The read of one photo stays one read.
        let one = FakeSDKThumbnailClient(
            nodes: [:], thumbnails: [:], sessionFailures: [unauthorized: errors[0]])
        await #expect(throws: ProtonDriveSDKError.self) { _ = try await read([unauthorized], client: one) }
        #expect(await one.nodeReads.count == 1)

        let forbidden = FakeSDKThumbnailClient(
            nodes: [:], thumbnails: [:],
            sessionFailures: [unauthorized: ProtonFailureTestFixture.api(httpCode: 403, wrapped: false)])
        let refusal = try await read([unauthorized], client: forbidden)
        #expect(reason(refusal[unauthorized]) != nil)
    }

    /// The batch fails for the error of one photo, and then the read of another photo fails on the network. That
    /// photo gets no refusal that would last until the next reload: the batch fails with the network error, and the
    /// feed asks again.
    @Test func aNetworkFailureOfOnePhotoFailsTheBatchAndRefusesNoPhoto() async throws {
        let client = FakeSDKThumbnailClient(
            nodes: [first: node(first, revision: "r1")], thumbnails: thumbnails((first, "r1", Data([1]))),
            failingNodes: [bad], offlineNodes: [offline], offlineOnlyAlone: true)
        let answers = ThumbnailAnswerBox()
        await #expect(throws: URLError.self) {
            try await SDKThumbnailReader.read([first, bad, offline], type: .thumbnail, client: client) {
                answers.set($0, $1)
            }
        }
        #expect(answers.all.isEmpty)
        #expect(await client.downloads.isEmpty)
        // The batch read failed for the error of the bad photo, so the reader did read the photos one by one.
        #expect(await client.nodeReads.count > 1)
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
    /// A node read that asks for one of these photos fails, as the native read does for a photo that it cannot read.
    private let failingNodes: Set<PhotoUID>
    /// The read of such a photo alone is cancelled. A read of it together with other photos fails with the error of a
    /// photo.
    private let cancellingNodes: Set<PhotoUID>
    /// A read that asks for one of these photos fails on the network.
    private let offlineNodes: Set<PhotoUID>
    /// The network failure comes only with a read of one photo. A read of several photos fails for the other bad photos
    /// first, as the native read ends at the first failing photo.
    private let offlineOnlyAlone: Bool
    /// A read that asks for one of these photos fails with this error of the request or of the session.
    private let sessionFailures: [PhotoUID: ProtonDriveSDKError]
    /// A node read that fails delivers the nodes of the photos before the failing one first, as the native read does.
    private let deliversBeforeFailure: Bool
    /// The failure comes through the callback of the read, after the delivered nodes, and the call itself returns.
    private let reportsFailureThroughCallback: Bool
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
        cancellingNodes: Set<PhotoUID> = [], offlineNodes: Set<PhotoUID> = [], offlineOnlyAlone: Bool = false,
        sessionFailures: [PhotoUID: ProtonDriveSDKError] = [:], deliversBeforeFailure: Bool = false,
        reportsFailureThroughCallback: Bool = false, alsoDeliversNodes: [PhotoUID] = [],
        alsoAnswers: [(SDKRevisionUid, Scripted)] = []
    ) {
        self.nodes = nodes
        self.thumbnails = thumbnails
        self.failingNodes = failingNodes
        self.cancellingNodes = cancellingNodes
        self.offlineNodes = offlineNodes
        self.offlineOnlyAlone = offlineOnlyAlone
        self.sessionFailures = sessionFailures
        self.deliversBeforeFailure = deliversBeforeFailure
        self.reportsFailureThroughCallback = reportsFailureThroughCallback
        self.alsoDeliversNodes = alsoDeliversNodes
        self.alsoAnswers = alsoAnswers
    }

    /// The error of one node: its key cannot be read. It says nothing about the connection.
    private static let nodeError = ProtonDriveSDKError(
        protoError: Proton_Drive_Sdk_Error.with {
            $0.type = "fixture-node"
            $0.domain = .cryptography
            $0.message = "No album node passphrase decryption key found"
        })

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
        // The native read ends at the first failing photo in the order of the request.
        var before: [PhotoUID] = []
        func end(with error: any Error) throws {
            if deliversBeforeFailure {
                for uid in before { if let node = nodes[uid] { onNodeEnumerated(.success(node)) } }
            }
            if reportsFailureThroughCallback {
                onNodeEnumerated(.failure(error))
                return
            }
            throw error
        }
        for uid in requested {
            if failingNodes.contains(uid) {
                try end(with: Self.nodeError)
                return
            }
            if let failure = sessionFailures[uid] {
                try end(with: failure)
                return
            }
            if cancellingNodes.contains(uid) {
                if requested.count == 1 { throw CancellationError() }
                try end(with: Self.nodeError)
                return
            }
            if offlineNodes.contains(uid), requested.count == 1 || !offlineOnlyAlone {
                throw URLError(.notConnectedToInternet)
            }
            before.append(uid)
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
                onThumbnailDownloaded(.success(ThumbnailDataWithId(revisionUid: revision, result: .success(data))))
            case .failure(let message):
                // The SDK's test initializer exists in debug builds only; a release build has just the public one.
                let failure = ProtonDriveSDKError(interopError: .wrongResult(message: message))
                onThumbnailDownloaded(.success(ThumbnailDataWithId(revisionUid: revision, result: .failure(failure))))
            case .sdkFailure(let failure):
                onThumbnailDownloaded(.success(ThumbnailDataWithId(revisionUid: revision, result: .failure(failure))))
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
