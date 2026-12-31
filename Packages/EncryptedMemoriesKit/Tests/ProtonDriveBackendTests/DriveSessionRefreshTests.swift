import Foundation
import KeychainTestSupport
import PhotosCore
import ProtonAuth
import Testing
import UploadCore

@testable import ProtonDriveBackend

/// A 401 for credentials that another request already replaced retries with the new credentials and
/// sends no refresh of its own; a refresh that runs for newer credentials is awaited first.
/// Only the waiter of the current refresh flight can retire it (#535).
@Suite("Drive session token refresh", .serialized)
struct DriveSessionRefreshTests {
    private struct Answer: Decodable {
        let code: Int
        enum CodingKeys: String, CodingKey { case code = "Code" }
    }

    /// The request with the old token gets its 401 only after another request refreshed the token.
    @Test func aLate401AfterARefreshRetriesWithTheNewTokenWithoutRefreshing() async throws {
        let server = RefreshServer.start(holding: [("/tests/held", 1)])
        defer { server.releaseAll() }
        let session = makeSession()

        let held = Task { try await session.getJSON("/tests/held", as: Answer.self) }
        try #require(await server.waitUntilHeld("/tests/held", 1))
        let other = try await session.getJSON("/tests/other", as: Answer.self)
        #expect(other.code == 1000)
        #expect(server.refreshCount == 1)

        server.release("/tests/held", 1)
        let late = try await held.value

        #expect(late.code == 1000)
        #expect(server.refreshCount == 1, "the late 401 must not send a second refresh")
        #expect(server.authorizations(for: "/tests/held") == ["Bearer test-access", "Bearer access-1"])
    }

    @Test func theSDKClientRetriesALate401WithTheNewTokenWithoutRefreshing() async throws {
        let server = RefreshServer.start(holding: [("/drive/tests/held", 1)])
        defer { server.releaseAll() }
        let client = makeClient(makeSession())

        let held = Task {
            await client.requestDriveApi(method: "GET", relativePath: "/drive/tests/held", content: Data(), headers: [])
        }
        try #require(await server.waitUntilHeld("/drive/tests/held", 1))
        let other = try await client.requestDriveApi(
            method: "GET", relativePath: "/drive/tests/other", content: Data(), headers: []
        ).get()
        #expect(other.statusCode == 200)
        #expect(server.refreshCount == 1)

        server.release("/drive/tests/held", 1)
        let late = try await held.value.get()

        #expect(late.statusCode == 200)
        #expect(server.refreshCount == 1, "the late 401 must not send a second refresh")
        #expect(server.authorizations(for: "/drive/tests/held") == ["Bearer test-access", "Bearer access-1"])
    }

    /// A small upload is resent once, with the new token, after its late 401; its body stays the same.
    @Test func aSmallUploadResendsOnceWithTheNewTokenAfterALate401() async throws {
        let server = RefreshServer.start(holding: [("/drive/tests/upload", 1)])
        defer { server.releaseAll() }
        let client = makeClient(makeSession())
        let body = Data("opaque multipart".utf8)

        let held = Task {
            await client.requestSmallUpload(
                method: "POST", url: "https://drive-api.proton.me/drive/tests/upload", content: body,
                metadata: Data(), headers: [])
        }
        try #require(await server.waitUntilHeld("/drive/tests/upload", 1))
        _ = try await client.requestDriveApi(
            method: "GET", relativePath: "/drive/tests/other", content: Data(), headers: []
        ).get()

        server.release("/drive/tests/upload", 1)
        let late = try await held.value.get()

        #expect(late.statusCode == 200)
        #expect(server.refreshCount == 1)
        #expect(server.authorizations(for: "/drive/tests/upload") == ["Bearer test-access", "Bearer access-1"])
        #expect(server.bodies(for: "/drive/tests/upload") == [body, body])
    }

    @Test(arguments: ["merge", "edit", "series", "direct", "pending", "failedRefresh", "second401"])
    func trashRequiresNewProofAfterRefresh(origin: String) async throws {
        let failed = origin == "failedRefresh"
        let server = RefreshServer.start(refreshFails: failed)
        defer { server.releaseAll() }
        let session = makeSession()
        func keeperExists() async throws -> Bool {
            let links = try await session.fetchLinkVisibility(
                shareID: "share", linkIDs: ["keeper"], requiresCompleteResponse: true, requiresExplicitPhotoRole: true)
            return links["keeper"]?.rootCopyAnswer == .activeMain
        }
        try #require(try await keeperExists())
        let directory = try TrashedSeriesRestoreJournalTests.Directory()
        defer { directory.remove() }
        let bridge = try await DriveSDKBridge.testBridge(
            directory: directory.url, session: session, governor: session.requestGovernor,
            protocols: [RefreshServerProtocol.self])
        let photos = [PhotoUID(volumeID: "volume", nodeID: "original")]
        if failed || origin == "second401" {
            let count = failed ? 1 : ExactDuplicateFinder.maximumTrashRequestSize + 1
            let pending = (0..<count).map { PhotoUID(volumeID: "volume", nodeID: "rejected-\($0)") }
            let result = await ProtonPendingRemoteEffects.runBatch(pending) { try await bridge.trashPending(pending) }
            #expect(result == (failed ? .refused(pending) : .retrying(pending)))
            #expect(server.refreshCount == 1)
            #expect(server.bodies(for: "/drive/v2/volumes/volume/trash_multiple").count == (failed ? 1 : 2))
            await bridge.shutdown()
            return
        }
        let personal = origin == "direct" || origin == "pending"
        do {
            switch origin {
            case "direct": try await bridge.trash(photos)
            case "pending": try await bridge.trashPending(photos)
            case "edit": try await bridge.trashReplaced(photos)
            case "series": try await bridge.trashSeries(photos) {}
            default: try await bridge.trashDuplicates(photos)
            }
            #expect(personal, "the caller must check the keeper again")
        } catch let error as UploadError {
            guard case .retryableBackend(401, _) = error else { throw error }
            #expect(!personal)
            #expect(ProtonPendingRemoteEffects.classify(error) == .retry)
        }
        await bridge.shutdown()
        #expect(server.refreshCount == 1)
        #expect(try await !keeperExists())
        #expect(server.bodies(for: "/drive/v2/volumes/volume/trash_multiple").count == (personal ? 2 : 1))
    }

    @Test func aFailedRefreshReturnsThe401AndTheNextRequestRefreshesAgain() async throws {
        let server = RefreshServer.start(refreshFails: true)
        defer { server.releaseAll() }
        let session = makeSession()

        await #expect(throws: ProtonAuthError.self) { try await session.getJSON("/tests/first", as: Answer.self) }
        await #expect(throws: ProtonAuthError.self) { try await session.getJSON("/tests/second", as: Answer.self) }

        #expect(server.refreshCount == 2, "a failed refresh changes no credentials")
        #expect(server.authorizations(for: "/tests/first") == ["Bearer test-access"])
    }

    /// The session's credentials authenticate a Drive API request even when the caller supplies its own.
    @Test func suppliedHeadersCannotReplaceTheSessionCredentials() async throws {
        let server = RefreshServer.start(firstTokenValid: true)
        defer { server.releaseAll() }

        let response = try await makeClient(makeSession()).requestDriveApi(
            method: "GET", relativePath: "/drive/tests/headers", content: Data(),
            headers: [("Authorization", ["Bearer supplied"]), ("x-pm-uid", ["supplied-uid"])]
        ).get()

        #expect(response.statusCode == 200)
        #expect(server.authorizations(for: "/drive/tests/headers") == ["Bearer test-access"])
        #expect(server.uids(for: "/drive/tests/headers") == ["test-uid"])
    }

    /// A late waiter of an earlier flight must not retire the flight that runs now.
    @Test func aLateWaiterOfAnEarlierFlightKeepsTheCurrentFlight() {
        var flights = RefreshFlight<Bool>()
        let first = flights.join { Task { true } }
        flights.retire(first.id)
        let second = flights.join { Task { true } }

        flights.retire(first.id)

        #expect(flights.id == second.id)
        let third = flights.join { Task { false } }
        #expect(third.id == second.id, "a new caller joins the current flight")
    }

    @Test func theWaiterOfTheCurrentFlightRetiresIt() {
        var flights = RefreshFlight<Bool>()
        let flight = flights.join { Task { true } }

        flights.retire(flight.id)

        #expect(flights.id == nil)
        #expect(flights.join { Task { true } }.id != flight.id)
    }

    @Test(.timeLimit(.minutes(1)))
    func direct429RebuildsHeadersAfterAnotherRequestRefreshes() async throws {
        let path = "/tests/held"
        let server = RefreshServer.start(holding: [(path, 1)], rateLimitedFirstPaths: [path])
        defer { server.releaseAll() }
        let session = makeSession()
        let held = Task { try await session.getJSON(path, as: Answer.self) }
        defer { held.cancel() }
        try #require(await server.waitUntilHeld(path, 1))
        _ = try await session.getJSON("/tests/other", as: Answer.self)
        server.release(path, 1)
        let result = try await held.value
        #expect(result.code == 1000)
        #expect(server.refreshCount == 1)
        #expect(server.authorizations(for: path) == ["Bearer test-access", "Bearer access-1"])
    }

    @Test(.timeLimit(.minutes(1)))
    func sdk429KeepsOriginalRequestAndGenerationUntilItsLate401() async throws {
        let path = "/drive/tests/held"
        let server = RefreshServer.start(holding: [(path, 1)], rateLimitedFirstPaths: [path])
        defer { server.releaseAll() }
        let session = makeSession()
        let client = makeClient(session)
        let held = Task {
            let response = try await client.requestDriveApi(
                method: "GET", relativePath: path, content: Data(), headers: []
            ).get()
            return response.statusCode
        }
        defer { held.cancel() }
        try #require(await server.waitUntilHeld(path, 1))
        _ = try await session.getJSON("/tests/other", as: Answer.self)
        server.release(path, 1)
        let status = try await held.value
        #expect(status == 200)
        #expect(server.refreshCount == 1)
        #expect(
            server.authorizations(for: path) == [
                "Bearer test-access", "Bearer test-access", "Bearer access-1",
            ])
    }

    private func makeSession() -> DriveSession {
        DriveSession(
            session: ProtonSession(
                uid: "test-uid", accessToken: "test-access", refreshToken: "test-refresh", keyPassword: "test-key"),
            store: SessionKeychainStore(
                service: "at.oncloud.encryptedmemories.tests.refresh-\(UUID().uuidString)",
                account: "default",
                keychain: MemoryKeychainStore()
            ),
            accountCacheDirectory: FileManager.default.temporaryDirectory,
            urlProtocolClasses: [RefreshServerProtocol.self]
        )
    }

    private func makeClient(_ session: DriveSession) -> SDKHttpClient {
        SDKHttpClient(
            driveSession: session, requestGovernor: session.requestGovernor,
            urlProtocolClasses: [RefreshServerProtocol.self])
    }
}

/// One request that the test holds. It opens once; every exit path of a test opens it, so nothing waits forever.
private final class RequestGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var opened = false

    func open() {
        let first = lock.withLock {
            defer { opened = true }
            return !opened
        }
        if first { semaphore.signal() }
    }

    func wait() { _ = semaphore.wait(timeout: .now() + 10) }
}

/// The server of one test. Its first token has expired unless `firstTokenValid`. Every refresh issues the next
/// token `access-<n>`; an API request succeeds only with the newest valid token. Listed occurrences of a path
/// are held until the test releases them. A new test starts a new server, so an old request never reads its state.
private final class RefreshServer: @unchecked Sendable {
    static let refreshPath = "/auth/v4/refresh"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var active: RefreshServer?

    private struct Recorded {
        let path: String
        let authorization: String?
        let uid: String?
        let body: Data
    }

    private let lock = NSLock()
    private let refreshFails: Bool
    private let holds: Set<String>
    private let rateLimitedFirstPaths: Set<String>
    private var issued = 0
    private var newestValid: Bool
    private var seen: [String: Int] = [:]
    private var gates: [String: RequestGate] = [:]
    private var answered: Set<String> = []
    private var recorded: [Recorded] = []

    private init(
        holding: [(String, Int)], refreshFails: Bool, firstTokenValid: Bool,
        rateLimitedFirstPaths: Set<String>
    ) {
        holds = Set(holding.map { "\($0.0)#\($0.1)" })
        self.refreshFails = refreshFails
        self.rateLimitedFirstPaths = rateLimitedFirstPaths
        newestValid = firstTokenValid
    }

    static func start(
        holding: [(String, Int)] = [], refreshFails: Bool = false, firstTokenValid: Bool = false,
        rateLimitedFirstPaths: Set<String> = []
    ) -> RefreshServer {
        let server = RefreshServer(
            holding: holding, refreshFails: refreshFails, firstTokenValid: firstTokenValid,
            rateLimitedFirstPaths: rateLimitedFirstPaths)
        lock.withLock { active = server }
        return server
    }

    static var current: RefreshServer? { lock.withLock { active } }

    var refreshCount: Int { lock.withLock { recorded.filter { $0.path == Self.refreshPath }.count } }

    func authorizations(for path: String) -> [String?] {
        lock.withLock { recorded.filter { $0.path == path }.map(\.authorization) }
    }

    func uids(for path: String) -> [String?] { lock.withLock { recorded.filter { $0.path == path }.map(\.uid) } }

    func bodies(for path: String) -> [Data] { lock.withLock { recorded.filter { $0.path == path }.map(\.body) } }

    func release(_ path: String, _ occurrence: Int) {
        lock.withLock { gates["\(path)#\(occurrence)"] }?.open()
    }

    func releaseAll() { lock.withLock { Array(gates.values) }.forEach { $0.open() } }

    func waitUntilHeld(_ path: String, _ occurrence: Int) async -> Bool {
        await eventually(timeout: .seconds(5)) { self.lock.withLock { self.gates["\(path)#\(occurrence)"] != nil } }
    }

    /// The gate of this request when the test holds it.
    func arrive(_ path: String) -> (key: String, gate: RequestGate?) {
        lock.withLock {
            let occurrence = (seen[path] ?? 0) + 1
            seen[path] = occurrence
            let key = "\(path)#\(occurrence)"
            guard holds.contains(key) else { return (key, nil) }
            let gate = RequestGate()
            gates[key] = gate
            return (key, gate)
        }
    }

    func answer(key: String, path: String, request: URLRequest, body: Data) -> (status: Int, body: String) {
        lock.withLock {
            answered.insert(key)
            recorded.append(
                Recorded(
                    path: path, authorization: request.value(forHTTPHeaderField: "Authorization"),
                    uid: request.value(forHTTPHeaderField: "x-pm-uid"), body: body))
            if path == "/drive/shares" {
                let share = #"{"ShareID":"share","VolumeID":"volume","LinkID":"root","State":1}"#
                return (200, #"{"Code":1000,"Shares":[\#(share)]}"#)
            }
            // The keeper disappears while the rejected trash request refreshes its credentials.
            if path == "/drive/shares/share/links/fetch_metadata" {
                let keeper =
                    #"{"LinkID":"keeper","State":1,"FileProperties":{"ActiveRevision":{"Photo":{"MainPhotoLinkID":null}}}}"#
                return (200, #"{"Code":1000,"Links":[\#(issued == 0 ? keeper : "")]}"#)
            }
            if path == Self.refreshPath {
                if refreshFails { return (401, "{}") }
                issued += 1
                newestValid = true
                return (200, #"{"AccessToken":"access-\#(issued)","RefreshToken":"refresh-\#(issued)"}"#)
            }
            if rateLimitedFirstPaths.contains(path), key == "\(path)#1" { return (429, "{}") }
            let newest = issued > 0 ? "Bearer access-\(issued)" : "Bearer test-access"
            let accepted = newestValid && request.value(forHTTPHeaderField: "Authorization") == newest
            if accepted && path.hasSuffix("/trash_multiple") {
                if String(decoding: body, as: UTF8.self).contains("rejected-") { return (401, "{}") }
                return (200, #"{"Code":1000,"Responses":[{"LinkID":"original","Response":{"Code":1000}}]}"#)
            }
            return accepted ? (200, #"{"Code":1000}"#) : (401, "{}")
        }
    }
}

private final class RefreshServerProtocol: URLProtocol {
    private var gate: RequestGate?

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let server = RefreshServer.current else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let path = request.url!.path
        let body = Self.body(request)
        let (key, gate) = server.arrive(path)
        self.gate = gate
        guard let gate else { return respond(server.answer(key: key, path: path, request: request, body: body)) }
        // Answer from another queue once the test releases it; the token check runs at answer time.
        DispatchQueue.global().async {
            gate.wait()
            self.respond(server.answer(key: key, path: path, request: self.request, body: body))
        }
    }

    private func respond(_ answer: (status: Int, body: String)) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { gate?.open() }

    private static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
        }
    }
}
