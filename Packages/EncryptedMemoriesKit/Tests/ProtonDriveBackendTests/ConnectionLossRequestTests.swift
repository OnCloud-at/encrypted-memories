import Foundation
import PhotosCore
import ProtonAuth
import Testing

@testable import ProtonDriveBackend

/// Which requests go out again after a connection failure.
@Suite(.serialized) struct ConnectionLossRequestTests {
    @Test func onlyReadsAndWritesThatNeverStartedAreSentAgain() async throws {
        let read = "/drive/shares/share/links/fetch_metadata"
        let write = "/drive/v2/volumes/volume/trash_multiple"
        for (path, code, attempts) in [
            (read, URLError.Code.networkConnectionLost, 2),
            // Proton can have run it: the caller finds out.
            (write, .networkConnectionLost, 1),
            (write, .timedOut, 1),
            (write, .notConnectedToInternet, 2),
        ] {
            LostConnectionProtocol.start(failingFirstWith: code)
            let session = DriveSession(
                session: ProtonSession(uid: "uid", accessToken: "", refreshToken: "", keyPassword: ""),
                store: SessionKeychainStore(service: "at.oncloud.encryptedmemories.tests.never-used"),
                accountCacheDirectory: FileManager.default.temporaryDirectory,
                requestGovernor: ProtonRequestGovernor(connectionLoss: .init(state: LibraryRuntimeState())),
                urlProtocolClasses: [LostConnectionProtocol.self])

            let answer = try? await session.send(path, method: "POST", body: [:])

            #expect((answer != nil) == (attempts == 2), "\(path) \(code)")
            #expect(LostConnectionProtocol.requests == attempts, "\(path) \(code)")
        }
    }
}

private final class LostConnectionProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var failure: URLError.Code?
    nonisolated(unsafe) private static var count = 0
    static var requests: Int { lock.withLock { count } }

    static func start(failingFirstWith code: URLError.Code) {
        lock.withLock { (failure, count) = (code, 0) }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let failure = Self.lock.withLock { () -> URLError.Code? in
            Self.count += 1
            defer { Self.failure = nil }
            return Self.failure
        }
        if let failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"Code":1000}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
