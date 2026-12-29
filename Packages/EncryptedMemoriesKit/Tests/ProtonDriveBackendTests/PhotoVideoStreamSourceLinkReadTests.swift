import Foundation
import PhotosCore
import ProtonAuth
import Testing

@testable import ProtonDriveBackend

#if DEBUG

    /// Two reads of the same link that overlap in time send one request. The answer, or the refusal, reaches every
    /// caller that joined. A read that starts after the first one ended asks the server again.
    @Suite("Photo video stream link reads", .serialized)
    struct PhotoVideoStreamSourceLinkReadTests {
        @Test func readsThatOverlapSendOneRequestAndShareItsAnswer() async throws {
            let source = makeSource()
            LinkGateHTTP.reset(status: 200)

            let reads = (0..<3).map { _ in Task { try await source.fetchLink("link") } }
            await source.waitUntilLinkReadsWait(3)
            LinkGateHTTP.release()
            for read in reads { #expect(try await read.value.linkID == "link") }

            #expect(LinkGateHTTP.requestCount == 1)
        }

        @Test func aReadAfterTheFirstEndedAsksTheServerAgain() async throws {
            let source = makeSource()
            LinkGateHTTP.reset(status: 200)
            LinkGateHTTP.release()

            _ = try await source.fetchLink("link")
            _ = try await source.fetchLink("link")

            #expect(LinkGateHTTP.requestCount == 2)
        }

        @Test func readsOfOtherLinksDoNotJoin() async throws {
            let source = makeSource()
            LinkGateHTTP.reset(status: 200)

            let reads = ["one", "two"].map { id in Task { try await source.fetchLink(id) } }
            await source.waitUntilLinkReadsWait(2)
            LinkGateHTTP.release()
            for read in reads { _ = try await read.value }

            #expect(LinkGateHTTP.requestCount == 2)
        }

        @Test func readsWithAnotherPriorityDoNotJoin() async throws {
            let source = makeSource()
            LinkGateHTTP.reset(status: 200)

            let user = Task { try await source.fetchLink("link") }
            let background = Task {
                try await ProtonRequestContext.$priority.withValue(.background) { try await source.fetchLink("link") }
            }
            await source.waitUntilLinkReadsWait(2)
            LinkGateHTTP.release()
            _ = try await user.value
            _ = try await background.value

            #expect(LinkGateHTTP.requestCount == 2)
        }

        @Test func aRefusalReachesEveryCallerThatJoined() async throws {
            let runtime = LibraryRuntimeState()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let source = makeSource(cache: VideoByteRangeCache(rootDirectory: root, runtimeState: runtime))
            LinkGateHTTP.reset(status: 403)

            let reads = (0..<2).map { _ in Task { try await source.fetchLink("link") } }
            await source.waitUntilLinkReadsWait(2)
            LinkGateHTTP.release()

            for read in reads { await #expect(throws: (any Error).self) { _ = try await read.value } }
            #expect(LinkGateHTTP.requestCount == 1)

            runtime.update { $0.storagePressure = .low }
            let uid = PhotoUID(volumeID: "volume", nodeID: "link")
            try await source.prefetchEncrypted(uid: uid)
            await #expect(throws: (any Error).self) { _ = try await source.prepare(uid: uid) }
        }

        @Test func aCallerThatStopsWaitingDoesNotCancelTheReadOfTheOthers() async throws {
            let source = makeSource()
            LinkGateHTTP.reset(status: 200)

            let stays = Task { try await source.fetchLink("link") }
            let leaves = Task { try await source.fetchLink("link") }
            await source.waitUntilLinkReadsWait(2)
            leaves.cancel()
            await #expect(throws: CancellationError.self) { _ = try await leaves.value }
            LinkGateHTTP.release()

            #expect(try await stays.value.linkID == "link")
            #expect(LinkGateHTTP.requestCount == 1)
        }

        @Test func shutdownEndsAReadThatStillWaitsForTheServer() async throws {
            let source = makeSource()
            LinkGateHTTP.reset(status: 200)

            let read = Task { try await source.fetchLink("link") }
            await source.waitUntilLinkReadsWait(1)
            await source.shutdown()
            let waiting = await source.waitingLinkReads
            LinkGateHTTP.release()
            let result = await read.result

            #expect(waiting == 0)
            #expect(throws: (any Error).self) { try result.get() }
        }

        private func makeSource(cache: VideoByteRangeCache = .shared) -> PhotoVideoStreamSource {
            let session = DriveSession(
                session: ProtonSession(uid: "test", accessToken: "", refreshToken: "", keyPassword: ""),
                store: SessionKeychainStore(service: "tests.link-read.unused"),
                accountCacheDirectory: FileManager.default.temporaryDirectory, urlProtocolClasses: [LinkGateHTTP.self])
            return PhotoVideoStreamSource(
                session: session, crypto: DriveCrypto(addressKeys: [], signers: []), shareID: "share", cache: cache)
        }
    }

    /// Answers every link request with a link named by the request path, but only after `release()`. A request that
    /// arrives after the release answers at once.
    private final class LinkGateHTTP: URLProtocol {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var status = 200
        nonisolated(unsafe) private static var count = 0
        nonisolated(unsafe) private static var released = false
        nonisolated(unsafe) private static var held: [LinkGateHTTP] = []

        static var requestCount: Int { lock.withLock { count } }

        static func reset(status: Int) {
            lock.withLock {
                self.status = status
                count = 0
                released = false
                held = []
            }
        }

        static func release() {
            let waiting = lock.withLock { () -> [LinkGateHTTP] in
                released = true
                defer { held = [] }
                return held
            }
            for request in waiting { request.answer() }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let answerNow = Self.lock.withLock { () -> Bool in
                Self.count += 1
                if !Self.released { Self.held.append(self) }
                return Self.released
            }
            if answerNow { answer() }
        }

        override func stopLoading() {}

        private func answer() {
            let status = Self.lock.withLock { Self.status }
            let linkID = request.url?.lastPathComponent ?? ""
            let body = Data(
                """
                {"Code":1000,"Link":{"LinkID":"\(linkID)","ParentLinkID":null,"NodeKey":"key","NodePassphrase":"pass"}}
                """.utf8)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
#endif
