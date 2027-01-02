import Foundation
import PhotosCore
import Testing

@testable import MLSearchAppleAdapter
@testable import MLSearchCore

@Suite(.serialized) struct URLSessionMLModelArtifactTransportTests {
    @Test func responseEndpointValidationRejectsEveryChangedComponent() {
        let automatic = URLSessionMLModelArtifactTransport(automaticWork: { true }).downloadConfiguration
        #expect(automatic.allowsExpensiveNetworkAccess && automatic.allowsConstrainedNetworkAccess)
        let expected = URL(string: "https://models.oncloud.at/models/test/weights.bin")!
        #expect(MLModelRequestIdentity.isExactEndpoint(expected, expected: expected))
        for changed in [
            "http://models.oncloud.at/models/test/weights.bin",
            "https://example.test/models/test/weights.bin",
            "https://models.oncloud.at:8443/models/test/weights.bin",
            "https://models.oncloud.at/models/other/weights.bin",
            "https://models.oncloud.at/models/test/weights.bin?token=1",
        ] {
            #expect(!MLModelRequestIdentity.isExactEndpoint(URL(string: changed), expected: expected))
        }
    }

    private final class RangeProtocol: URLProtocol {
        private final class ChunkDelivery: @unchecked Sendable {
            weak var owner: RangeProtocol?
            let body: Data
            let chunkSize: Int

            init(owner: RangeProtocol, body: Data, chunkSize: Int) {
                self.owner = owner
                self.body = body
                self.chunkSize = chunkSize
            }
        }

        nonisolated(unsafe) static var payload = Data()
        nonisolated(unsafe) static var requests: [URLRequest] = []
        nonisolated(unsafe) static var responseChunkSize: Int?
        nonisolated(unsafe) static var statusCode = 206
        nonisolated(unsafe) static var contentRangeStartDelta = 0
        /// When set, the first answer is a 302 redirect to this URL instead of the payload.
        nonisolated(unsafe) static var redirectTarget: URL?
        /// When set, runs once and the connection of that request breaks.
        nonisolated(unsafe) static var breaksNextRequest: (() -> Void)?
        nonisolated(unsafe) static var holdsNextRequest: (() -> Void)?
        private var loadingTask: Task<Void, Never>?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requests.append(request)
            if let hold = Self.holdsNextRequest {
                Self.holdsNextRequest = nil
                hold()
                return
            }
            if let breaks = Self.breaksNextRequest {
                Self.breaksNextRequest = nil
                breaks()
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            // Only the original host redirects. A followed redirect asks the target host without a Range header, so
            // this stub answers it with a bad server response. The list of requested hosts tells a followed
            // redirect from a refused one.
            if let target = Self.redirectTarget, request.url?.host != target.host {
                let redirect = HTTPURLResponse(
                    url: request.url!, statusCode: 302, httpVersion: nil,
                    headerFields: ["Location": target.absoluteString])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
                // The task delegate decides after this call. A refused redirect leaves this load to answer with the
                // redirect itself, as a real HTTP stack does; a followed one stops it first, which cancels the answer.
                let delivery = ChunkDelivery(owner: self, body: Data(), chunkSize: 0)
                loadingTask = Task { [delivery] in
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled, let owner = delivery.owner else { return }
                    owner.client?.urlProtocol(owner, didReceive: redirect, cacheStoragePolicy: .notAllowed)
                    owner.client?.urlProtocolDidFinishLoading(owner)
                }
                return
            }
            let range = request.value(forHTTPHeaderField: "Range") ?? ""
            let bounds =
                range
                .replacingOccurrences(of: "bytes=", with: "")
                .split(separator: "-")
                .compactMap { Int($0) }
            guard bounds.count == 2 else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            let requestedLower = bounds[0]
            let requestedUpper = min(bounds[1], Self.payload.count - 1)
            let lower = Self.statusCode == 200 ? 0 : requestedLower
            let upper = Self.statusCode == 200 ? Self.payload.count - 1 : requestedUpper
            let body = upper >= lower ? Self.payload.subdata(in: lower..<(upper + 1)) : Data()
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: Self.statusCode,
                httpVersion: nil,
                headerFields: [
                    "Content-Length": String(body.count),
                    "Content-Range": "bytes \(lower + Self.contentRangeStartDelta)-\(upper)/\(Self.payload.count)",
                ]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let responseChunkSize = Self.responseChunkSize {
                let delivery = ChunkDelivery(owner: self, body: body, chunkSize: responseChunkSize)
                loadingTask = Task { [delivery] in
                    guard let owner = delivery.owner else { return }
                    var offset = 0
                    while offset < delivery.body.count, !Task.isCancelled {
                        let end = min(delivery.body.count, offset + delivery.chunkSize)
                        owner.client?.urlProtocol(
                            owner,
                            didLoad: delivery.body.subdata(in: offset..<end)
                        )
                        offset = end
                        try? await Task.sleep(for: .milliseconds(2))
                    }
                    guard !Task.isCancelled else { return }
                    owner.client?.urlProtocolDidFinishLoading(owner)
                }
            } else {
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        override func stopLoading() {
            loadingTask?.cancel()
            loadingTask = nil
        }
    }

    private func configureProtocol(payload: Data, chunkSize: Int? = nil) {
        RangeProtocol.payload = payload
        RangeProtocol.requests = []
        RangeProtocol.responseChunkSize = chunkSize
        RangeProtocol.statusCode = 206
        RangeProtocol.contentRangeStartDelta = 0
        RangeProtocol.redirectTarget = nil
        RangeProtocol.holdsNextRequest = nil
    }

    @Test func refusesAnHTTPRedirectInsteadOfFollowingIt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-redirect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data((0..<251).map(UInt8.init))
        configureProtocol(payload: payload)
        RangeProtocol.redirectTarget = URL(string: "https://other.example/models/test/weights.bin")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let transport = URLSessionMLModelArtifactTransport(session: URLSession(configuration: configuration))

        do {
            try await transport.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                to: destination,
                expectedByteCount: Int64(payload.count),
                progress: { _, _ in }
            )
            Issue.record("A redirected answer must not complete the download")
        } catch let error as MLArtifactTransportError {
            #expect(error == .httpStatus(302), "the refused redirect reaches the transport as its own answer")
        } catch {
            Issue.record("Expected the status of the refused redirect, received \(error)")
        }

        #expect(RangeProtocol.requests.map { $0.url?.host } == ["models.oncloud.at"], "the redirect was followed")
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func resumesFromPartialFileAndIdentifiesTheApp() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-range-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data((0..<251).map(UInt8.init))
        try payload.prefix(37).write(to: destination)
        configureProtocol(payload: payload)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let transport = URLSessionMLModelArtifactTransport(session: URLSession(configuration: configuration))

        let automatic = URLSessionMLModelArtifactTransport(
            session: URLSession(configuration: configuration), automaticWork: { false })
        await #expect(throws: CancellationError.self) {
            try await automatic.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!, to: destination,
                expectedByteCount: Int64(payload.count), progress: { _, _ in })
        }
        #expect(RangeProtocol.requests.isEmpty)
        #expect(try Data(contentsOf: destination) == payload.prefix(37))
        // The switch closes just after the range was admitted, before the URL task starts.
        let access = FaceRecognitionAccess()
        access.enable()
        let revoked = URLSessionMLModelArtifactTransport(
            session: URLSession(configuration: configuration), access: access,
            automaticWork: {
                let allowed = access.isEnabled
                _ = access.revoke()
                return allowed
            })
        await #expect(throws: CancellationError.self) {
            try await revoked.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!, to: destination,
                expectedByteCount: Int64(payload.count), progress: { _, _ in })
        }
        #expect(RangeProtocol.requests.isEmpty)
        #expect(try Data(contentsOf: destination) == payload.prefix(37))
        try await transport.download(
            from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
            to: destination,
            expectedByteCount: Int64(payload.count),
            progress: { _, _ in }
        )

        #expect(try Data(contentsOf: destination) == payload)
        #expect(RangeProtocol.requests.first?.value(forHTTPHeaderField: "Range") == "bytes=37-250")
        #expect(
            RangeProtocol.requests.allSatisfy {
                $0.value(forHTTPHeaderField: MLModelRequestIdentity.headerName) == MLModelRequestIdentity.appIdentifier
            })
    }

    @Test func reportsProgressWhileOneRangeIsStillArriving() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-progress-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data(repeating: 0xAB, count: 2 << 20)
        configureProtocol(payload: payload, chunkSize: 64 << 10)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let transport = URLSessionMLModelArtifactTransport(session: URLSession(configuration: configuration))
        let progress = ProgressRecorder()

        try await transport.download(
            from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
            to: destination,
            expectedByteCount: Int64(payload.count)
        ) { received, _ in
            progress.append(received)
        }

        let values = progress.values
        #expect(values == values.sorted())
        #expect(values.contains { $0 > 0 && $0 < Int64(payload.count) })
        #expect(values.last == Int64(payload.count))
    }

    @Test func cancellationStopsTheDelegateBackedTransfer() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data(repeating: 0xCD, count: 8 << 20)
        configureProtocol(payload: payload, chunkSize: 64 << 10)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let transport = URLSessionMLModelArtifactTransport(session: URLSession(configuration: configuration))

        let progress = ProgressProbe(expectedByteCount: Int64(payload.count))
        let transfer = Task {
            try await transport.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                to: destination,
                expectedByteCount: Int64(payload.count),
                progress: { received, _ in await progress.record(received) }
            )
        }
        await progress.waitForIntermediateProgress()
        transfer.cancel()

        do {
            try await transfer.value
            Issue.record("A cancelled model transfer must not complete successfully")
        } catch is CancellationError {
            // Expected: lifecycle cancellation remains distinct from a retryable network failure.
        } catch {
            Issue.record("Expected CancellationError, received \(error)")
        }
    }

    @Test func rejectsMismatchedContentRangeWithoutMutatingPartialFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-bad-range-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data((0..<251).map(UInt8.init))
        let original = Data(payload.prefix(37))
        try original.write(to: destination)
        configureProtocol(payload: payload)
        RangeProtocol.contentRangeStartDelta = 1
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let transport = URLSessionMLModelArtifactTransport(session: URLSession(configuration: configuration))

        await #expect(throws: MLArtifactTransportError.invalidContentRange) {
            try await transport.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                to: destination,
                expectedByteCount: Int64(payload.count),
                progress: { _, _ in }
            )
        }
        #expect(try Data(contentsOf: destination) == original)
    }

    @Test func ignoredRangeDiscardsPartialAndReportsUnsupportedResume() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-ignored-range-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data((0..<251).map(UInt8.init))
        try payload.prefix(37).write(to: destination)
        configureProtocol(payload: payload)
        RangeProtocol.statusCode = 200
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let transport = URLSessionMLModelArtifactTransport(session: URLSession(configuration: configuration))

        await #expect(throws: MLArtifactTransportError.rangeUnsupported) {
            try await transport.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                to: destination,
                expectedByteCount: Int64(payload.count),
                progress: { _, _ in }
            )
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func emptyOrWrongSizeHTTP200ResponseThrowsWithoutRetrying() async throws {
        func rejects<Failure: Error & Equatable>(_ payload: Data, _ expectedError: Failure) async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("model-short-200-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let destination = root.appendingPathComponent("weights.partial")
            configureProtocol(payload: payload)
            RangeProtocol.statusCode = 200
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RangeProtocol.self]
            let transport = URLSessionMLModelArtifactTransport(session: URLSession(configuration: configuration))

            await #expect(throws: expectedError) {
                try await transport.download(
                    from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                    to: destination,
                    expectedByteCount: 251,
                    progress: { _, _ in }
                )
            }
            #expect(RangeProtocol.requests.count == 1)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
        }
        try await rejects(Data(), MLArtifactTransportError.responseTooSmall)
        // A complete file of another size fails verification, like a wrong checksum.
        for size in [37, 300] {
            try await rejects(
                Data(repeating: 0xAB, count: size),
                MLModelInstallError.sizeMismatch(artifact: "weights.bin", expected: 251, actual: Int64(size)))
        }
    }

    @Test func aBackgroundDownloadWaitsForWiFiAndTheForegroundDoesNot() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-background-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data((0..<251).map(UInt8.init))
        configureProtocol(payload: payload)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(
                network: LibraryNetworkState(isExpensive: true), executionOpportunity: .backgroundPermitted,
                backgroundTurns: [.searchIndex]))
        let transport = URLSessionMLModelArtifactTransport(
            session: URLSession(configuration: configuration), runtimeState: runtime)
        func download() async throws {
            try await transport.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!, to: destination,
                expectedByteCount: Int64(payload.count), progress: { _, _ in })
        }

        await #expect(throws: CancellationError.self) { try await download() }
        // An Ethernet or VPN path can be free of cost and is still no Wi-Fi.
        runtime.update { $0.network = LibraryNetworkState(usedInterfaces: [.other]) }
        await #expect(throws: CancellationError.self) { try await download() }
        #expect(!FileManager.default.fileExists(atPath: destination.path))

        runtime.update {
            $0.network = LibraryNetworkState(usedInterfaces: [.wifi])
            $0.backgroundTurns = [.backup]
        }
        await #expect(throws: CancellationError.self, "the turn belongs to other work") { try await download() }
        runtime.update { $0.backgroundTurns = [.searchIndex] }
        try await download()
        #expect(try Data(contentsOf: destination) == payload)
        try FileManager.default.removeItem(at: destination)

        // Wi-Fi goes away while the request runs. The request is not sent again on the next network.
        RangeProtocol.breaksNextRequest = {
            runtime.update { $0.network = LibraryNetworkState(isExpensive: true, usedInterfaces: [.cellular]) }
        }
        await #expect(throws: CancellationError.self) { try await download() }

        runtime.update { $0.executionOpportunity = .foregroundActive }
        try await download()
        #expect(try Data(contentsOf: destination) == payload)
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            (false, false, false), (false, true, false), (true, false, false), (true, false, true),
        ])
    func aNetworkOrExecutionChangeCancelsAnInFlightRange(
        startedInForeground: Bool, lowDataMode: Bool, recognizingFaces: Bool
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-lost-wifi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data((0..<251).map(UInt8.init))
        let saved = Data(payload.prefix(37))
        try saved.write(to: destination)
        configureProtocol(payload: payload)
        let (requests, requested) = AsyncStream<Void>.makeStream()
        RangeProtocol.holdsNextRequest = { requested.yield() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(
                network: LibraryNetworkState(usedInterfaces: [.wifi]),
                executionOpportunity: startedInForeground ? .foregroundActive : .backgroundPermitted,
                backgroundTurns: [.searchIndex]))
        let access = recognizingFaces ? FaceRecognitionAccess() : nil
        access?.enable()
        let transport = URLSessionMLModelArtifactTransport(
            session: URLSession(configuration: configuration), runtimeState: runtime, access: access, automaticWork: nil
        )
        let transfer = Task {
            try await transport.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                to: destination, expectedByteCount: Int64(payload.count), progress: { _, _ in })
        }
        defer { transfer.cancel() }
        var iterator = requests.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        runtime.update {
            $0.executionOpportunity = .backgroundPermitted
            if lowDataMode {
                $0.network = LibraryNetworkState(isConstrained: true, usedInterfaces: [.wifi])
            } else if !startedInForeground {
                $0.network = LibraryNetworkState(isExpensive: true, usedInterfaces: [.cellular])
            }
        }

        if recognizingFaces {
            await #expect(throws: FaceTransferPause.self) { try await transfer.valueUntilCancelled() }
        } else {
            await #expect(throws: CancellationError.self) { try await transfer.valueUntilCancelled() }
        }
        #expect(try Data(contentsOf: destination) == saved)
        #expect(RangeProtocol.requests.count == 1)
        #expect(RangeProtocol.requests.first?.allowsCellularAccess == startedInForeground)
        #expect(RangeProtocol.requests.first?.allowsExpensiveNetworkAccess == startedInForeground)
        #expect(RangeProtocol.requests.first?.allowsConstrainedNetworkAccess == startedInForeground)
    }

    @Test func aBackgroundServerThatIgnoresRangeKeepsTheSavedBytes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-background-200-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data((0..<251).map(UInt8.init))
        let saved = Data(payload.prefix(37))
        try saved.write(to: destination)
        configureProtocol(payload: payload)
        RangeProtocol.statusCode = 200
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(
                network: LibraryNetworkState(usedInterfaces: [.wifi]), executionOpportunity: .backgroundPermitted,
                backgroundTurns: [.searchIndex]))
        let transport = URLSessionMLModelArtifactTransport(
            session: URLSession(configuration: configuration), runtimeState: runtime)

        await #expect(throws: CancellationError.self) {
            try await transport.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                to: destination, expectedByteCount: Int64(payload.count), progress: { _, _ in })
        }
        let access = FaceRecognitionAccess()
        access.enable()
        let faces = URLSessionMLModelArtifactTransport(
            session: URLSession(configuration: configuration), runtimeState: runtime, access: access,
            automaticWork: nil)
        await #expect(throws: FaceTransferPause.self) {
            try await faces.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                to: destination, expectedByteCount: Int64(payload.count), progress: { _, _ in })
        }
        #expect(try Data(contentsOf: destination) == saved)
    }

    @Test func propagatesRangeNotSatisfiableWithoutDestroyingPartialFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-range-416-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("weights.partial")
        let payload = Data((0..<251).map(UInt8.init))
        let original = Data(payload.prefix(37))
        try original.write(to: destination)
        configureProtocol(payload: payload)
        RangeProtocol.statusCode = 416
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeProtocol.self]
        let transport = URLSessionMLModelArtifactTransport(session: URLSession(configuration: configuration))

        await #expect(throws: MLArtifactTransportError.httpStatus(416)) {
            try await transport.download(
                from: URL(string: "https://models.oncloud.at/models/test/weights.bin")!,
                to: destination,
                expectedByteCount: Int64(payload.count),
                progress: { _, _ in }
            )
        }
        #expect(try Data(contentsOf: destination) == original)
    }

    private final class ProgressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Int64] = []

        func append(_ value: Int64) {
            lock.withLock { storage.append(value) }
        }

        var values: [Int64] {
            lock.withLock { storage }
        }
    }

    private actor ProgressProbe {
        private let expectedByteCount: Int64
        private var observedIntermediate = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(expectedByteCount: Int64) {
            self.expectedByteCount = expectedByteCount
        }

        func record(_ received: Int64) {
            guard received > 0, received < expectedByteCount else { return }
            observedIntermediate = true
            let continuations = waiters
            waiters.removeAll(keepingCapacity: false)
            continuations.forEach { $0.resume() }
        }

        func waitForIntermediateProgress() async {
            guard !observedIntermediate else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}
