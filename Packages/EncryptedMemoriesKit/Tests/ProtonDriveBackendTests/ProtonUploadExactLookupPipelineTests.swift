import Foundation
import ProtonAuth
import Testing
import UploadCore

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

extension DriveSessionStubSuite {
    /// The service and the backup pipeline together. The exact lookup of the service turns a failed query into no
    /// match, and the pipeline must still read that no match after a failed name lookup as a failed lookup.
    @Suite struct ProtonUploadExactLookupPipelineTests {
        private func session() -> DriveSession {
            DriveSession(
                session: ProtonSession(uid: "test", accessToken: "at", refreshToken: "rt", keyPassword: "kp"),
                store: SessionKeychainStore(service: "at.oncloud.encryptedmemories.tests.never-used"),
                accountCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                urlProtocolClasses: [StubURLProtocol.self])
        }

        @Test func aThrownExactQueryAfterAFailedNameLookupIsAFailedLookupNotNoCopy() async throws {
            StubURLProtocol.reset()
            StubURLProtocol.route(
                "POST /drive/volumes/vol/photos/duplicates", status: 400,
                json: #"{"Code":2028,"Error":"Service answer"}"#)
            let manifest = try #require(
                UploadIdentityManifestStore(
                    url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")))
            defer { manifest.close() }
            let client = ScriptedPhotoDuplicatesClient(
                failure: ProtonDriveSDKError(interopError: .wrongSDKResponse(message: "fixture")))
            let service = ProtonUploadDedupeService(
                session: session(), crypto: DriveCrypto(addressKeys: [], signers: []),
                photosClient: client, contentIndexStore: manifest,
                material: .init(
                    context: .init(volumeID: "vol", shareID: "share", rootLinkID: "root"),
                    rootKey: .init(armored: "", passphrase: ""), hashKey: Data(), epoch: "epoch"),
                contextProvider: { throw UploadError.backend("unexpected context lookup") })
            let pipeline = UploadDedupePipeline(store: manifest, checker: service)
            let url = URL(fileURLWithPath: "/photos/IMG_0001.HEIC")
            let photo = UploadResourceDescriptor(
                source: .file(url), fileURL: url, filename: "IMG_0001.HEIC", fileSize: 10,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                precomputedSHA1Digest: Data(repeating: 7, count: 20))

            await #expect(throws: (any Error).self) { _ = try await pipeline.resolve(photo) }

            // The exact lookup ran, and its empty answer did not turn the failed name lookup into "no copy".
            #expect(client.log.calls.count == 1)
            #expect(StubURLProtocol.requests().contains { $0.path == "/drive/volumes/vol/photos/duplicates" })
            #expect(manifest.record(for: photo.source)?.outcome == nil)
        }
    }
}
