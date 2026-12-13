import Foundation
import PhotosCore
import ProtonAuth
import Testing
import UploadCore

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

/// The exact duplicate lookup of the backup. A match that this lookup returns can make the backup skip a photo, so
/// only an active, finished copy may pass. The SDK answers with more kinds of matches than the backup may adopt.
@Suite struct ProtonUploadExactLookupTests {
    private let name = "IMG_0001.HEIC"
    private let digest = Data(repeating: 7, count: 20)
    private let active = SDKNodeUid(volumeID: "vol", nodeID: "active")

    /// Runs `body` with a service over `client`, and closes the store of the service after it.
    private func withService<T>(
        _ client: ScriptedPhotoDuplicatesClient, _ body: (ProtonUploadDedupeService) async throws -> T
    ) async throws -> T {
        let manifest = try #require(
            UploadIdentityManifestStore(
                url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")))
        defer { manifest.close() }
        let service = ProtonUploadDedupeService(
            session: DriveSession(
                session: ProtonSession(uid: "test", accessToken: "at", refreshToken: "rt", keyPassword: "kp"),
                store: SessionKeychainStore(service: "at.oncloud.encryptedmemories.tests.never-used"),
                accountCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                urlProtocolClasses: [StubURLProtocol.self]),
            crypto: DriveCrypto(addressKeys: [], signers: []),
            photosClient: client, contentIndexStore: manifest,
            material: .init(
                context: .init(volumeID: "vol", shareID: "share", rootLinkID: "root"),
                rootKey: .init(armored: "", passphrase: ""), hashKey: Data(), epoch: "epoch"),
            contextProvider: { throw UploadError.backend("unexpected context lookup") })
        return try await body(service)
    }

    private func lookup(_ client: ScriptedPhotoDuplicatesClient) async throws -> [PhotoUID] {
        try await withService(client) {
            try await $0.findExactActiveDuplicates(correctedName: name, sha1Digest: digest)
        }
    }

    private func timeline(
        _ uid: SDKNodeUid, unfinished: Bool = false, clientUid: String? = nil
    ) -> PhotoDuplicateMatch {
        .timeline(nodeUid: uid, isUnfinishedUpload: unfinished, clientUid: clientUid)
    }

    @Test func asksForTheTimelineOnlyWithOneQueryAndTheContentDigest() async throws {
        let client = ScriptedPhotoDuplicatesClient()
        _ = try await lookup(client)

        let call = try #require(client.log.calls.first)
        #expect(client.log.calls.count == 1)
        #expect(call.matchTypes == [.timeline])
        #expect(call.queries.map(\.name) == [name])
        #expect(call.sha1 == digest)
    }

    @Test func anActiveFinishedCopyIsReturned() async throws {
        let client = ScriptedPhotoDuplicatesClient(answering: .duplicate([timeline(active)]))
        let result = try await lookup(client)
        #expect(result == [PhotoUID(volumeID: "vol", nodeID: "active")])
    }

    @Test func noDuplicateIsAnEmptyAnswer() async throws {
        let client = ScriptedPhotoDuplicatesClient(answering: .notDuplicate)
        let result = try await lookup(client)
        #expect(result.isEmpty)
    }

    /// An unfinished upload matches by name alone and may be a copy that another device has not finished. It never
    /// proves a backup.
    @Test func anUnfinishedUploadNeverCountsAsACopy() async throws {
        let unfinished = SDKNodeUid(volumeID: "vol", nodeID: "other-device")
        let client = ScriptedPhotoDuplicatesClient(
            answering: .duplicate([timeline(unfinished, unfinished: true, clientUid: "other"), timeline(active)]))
        let result = try await lookup(client)
        #expect(result == [PhotoUID(volumeID: "vol", nodeID: "active")])

        let onlyUnfinished = ScriptedPhotoDuplicatesClient(
            answering: .duplicate([timeline(unfinished, unfinished: true)]))
        let none = try await lookup(onlyUnfinished)
        #expect(none.isEmpty)
    }

    /// The SDK reads a duplicate row without a link state as deleted. The backup reads such a row first, because an
    /// omitted state can be a copy that another device is still uploading. The SDK kind `removed` is never adopted.
    @Test func aRemovedMatchIsNeverAdopted() async throws {
        let client = ScriptedPhotoDuplicatesClient(
            answering: .duplicate([.removed(nodeUid: active), .removed(nodeUid: nil)]))
        let result = try await lookup(client)
        #expect(result.isEmpty)
    }

    @Test func aFailedQueryIsAThrownError() async throws {
        let failed = ProtonDriveSDKError(interopError: .wrongSDKResponse(message: "fixture"))
        let client = ScriptedPhotoDuplicatesClient(answering: .error(failed))
        await #expect(throws: ProtonDriveSDKError.self) {
            _ = try await withService(client) {
                try await $0.exactTimelineMatches(correctedName: name, sha1Digest: digest)
            }
        }
        // The caller keeps the ordinary fallback: the backup then reads the detailed rows and fails closed there.
        let result = try await lookup(client)
        #expect(result.isEmpty)
    }

    @Test func aQueryWithoutAResultIsAThrownError() async throws {
        let client = ScriptedPhotoDuplicatesClient(status: { _ in nil })
        await #expect(throws: ProtonUploadDedupeError.missingExactAnswer) {
            _ = try await withService(client) {
                try await $0.exactTimelineMatches(correctedName: name, sha1Digest: digest)
            }
        }
    }

    /// A result for a query that nobody asked is not the answer to the query. It never decides, and it does not hide
    /// that the real answer is missing.
    @Test func aResultForAnotherQueryIsNeverTheAnswer() async throws {
        let stranger = ScriptedPhotoDuplicatesClient(
            results: [.init(queryId: "stranger", status: .duplicate([timeline(active)]))])
        await #expect(throws: ProtonUploadDedupeError.missingExactAnswer) {
            _ = try await withService(stranger) {
                try await $0.exactTimelineMatches(correctedName: name, sha1Digest: digest)
            }
        }
        let withOwn = ScriptedPhotoDuplicatesClient(
            results: [
                .init(
                    queryId: "stranger", status: .duplicate([timeline(SDKNodeUid(volumeID: "vol", nodeID: "stray"))])),
                .init(queryId: ProtonUploadDedupeService.exactQueryID, status: .notDuplicate),
            ])
        let result = try await withService(withOwn) {
            try await $0.exactTimelineMatches(correctedName: name, sha1Digest: digest)
        }
        #expect(result.isEmpty)
    }

    /// The SDK gives one result for each query. A second result for the same query is a conflict that no order of
    /// the two can settle: the first answer must not hide it, whether it is a copy or no copy.
    @Test func twoResultsForTheOneQueryAreAThrownConflict() async throws {
        let id = ProtonUploadDedupeService.exactQueryID
        let orders: [[PhotoDuplicateResult.Status]] = [
            [.duplicate([timeline(active)]), .notDuplicate],
            [.notDuplicate, .duplicate([timeline(active)])],
            [.duplicate([timeline(active)]), .duplicate([timeline(active)])],
        ]
        for statuses in orders {
            let client = ScriptedPhotoDuplicatesClient(results: statuses.map { .init(queryId: id, status: $0) })
            await #expect(throws: ProtonUploadDedupeError.conflictingExactAnswers) {
                _ = try await withService(client) {
                    try await $0.exactTimelineMatches(correctedName: name, sha1Digest: digest)
                }
            }
        }
    }

    /// The detailed rows keep the meaning that the SDK does not give a missing state: no state is unknown, never
    /// deleted, so the backup reads the link before it decides (#1609).
    @Test func aDuplicateRowWithoutALinkStateKeepsNoState() throws {
        let json = Data(#"{"Hash":"name","ContentHash":"content","LinkID":"link"}"#.utf8)
        let row = ProtonUploadDedupeService.remoteDuplicate(
            try JSONDecoder().decode(PhotoDuplicateEntry.self, from: json))
        #expect(row.linkState == nil)
        #expect(row.linkID == "link")
    }
}
