import CProtonDriveSDK
import Foundation
import ProtonAuth
import SwiftProtobuf
import Testing

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

@Suite("SDK cancellation adaptation")
struct SDKCancellableOperationTests {
    @Test(arguments: [false, true])
    func cancellationRPCIsJoinedAfterNonCooperativeOperationReturns(operationFails: Bool) async {
        struct OperationFailure: Error {}
        let probe = JoinedCancellationProbe()
        let returned = CancellationReturnProbe()
        let task = Task {
            do {
                _ = try await SDKCancellableOperation.run { token in
                    await probe.runOperation(token)
                    if operationFails { throw OperationFailure() }
                    return 42
                } cancel: { token in
                    await probe.runCancellation(token)
                }
            } catch {}
            await returned.markReturned()
        }

        while await probe.operationToken == nil {
            await Task.yield()
        }
        task.cancel()
        while await probe.cancellationToken == nil {
            await Task.yield()
        }

        await probe.releaseOperation()
        while await probe.operationReturned == false {
            await Task.yield()
        }
        #expect(
            await returned.hasReturned == false,
            "the wrapper must retain the native cancel owner after the operation settles")
        #expect(await probe.cancellationCount == 1)

        await probe.releaseCancellation()
        await task.value
        #expect(await returned.hasReturned)
        #expect(await probe.cancellationToken == probe.operationToken)
        #expect(await probe.cancellationCount == 1)
    }

    @Test func enumerationCollectorPreservesOrderAfterCompletion() throws {
        let collector = SDKEnumerationCollector<Int>()

        collector.receive(.success(3))
        collector.receive(.success(5))
        collector.receive(.success(8))

        #expect(try collector.collected() == [3, 5, 8])
    }

    @Test func enumerationCollectorRejectsPartialResultAfterFirstError() {
        struct ExpectedFailure: Error {}
        let collector = SDKEnumerationCollector<Int>()

        collector.receive(.success(3))
        collector.receive(.failure(ExpectedFailure()))
        collector.receive(.success(8))

        #expect(throws: ExpectedFailure.self) {
            try collector.collected()
        }
    }
}

private actor CancellationReturnProbe {
    private(set) var hasReturned = false

    func markReturned() {
        hasReturned = true
    }
}

private actor JoinedCancellationProbe {
    private(set) var operationToken: UUID?
    private(set) var cancellationToken: UUID?
    private(set) var cancellationCount = 0
    private(set) var operationReturned = false
    private var operationContinuation: CheckedContinuation<Void, Never>?
    private var cancellationContinuation: CheckedContinuation<Void, Never>?

    func runOperation(_ token: UUID) async {
        operationToken = token
        await withCheckedContinuation { operationContinuation = $0 }
        operationReturned = true
    }

    func runCancellation(_ token: UUID) async {
        cancellationToken = token
        cancellationCount += 1
        await withCheckedContinuation { cancellationContinuation = $0 }
    }

    func releaseOperation() {
        operationContinuation?.resume()
        operationContinuation = nil
    }

    func releaseCancellation() {
        cancellationContinuation?.resume()
        cancellationContinuation = nil
    }
}

#if DEBUG
    extension SDKCancellableOperationTests {
        @Test(arguments: [false, true])
        func cancelingBeforeTheLookupTokenExistsPreventsDispatch(alsoExplicitlyCancels: Bool) async throws {
            let native = NativeCancellationFixture(holding: [.tokenCreation])
            try await native.withClient { client in
                let operation = Task {
                    try await SDKCancellableOperation.run { token in
                        try await client.findPhotoDuplicates(
                            queries: [.init(queryId: "fixture", name: "photo.jpg")], matchTypes: [.timeline],
                            sha1Provider: { _ in Data() }, cancellationToken: token, onResult: { _ in })
                    } cancel: { token in
                        if alsoExplicitlyCancels {
                            try? await client.cancelFindPhotoDuplicates(cancellationToken: token)
                        }
                        native.finishedEarlyCancellation.yield()
                    }
                }
                let creation = try #require(await native.heldTokenRequests.first { _ in true })
                operation.cancel()
                _ = await native.earlyCancellation.first { _ in true }
                native.respond(creation, value: 42)
                await #expect(throws: CancellationError.self) { try await operation.value }
                #expect(native.requests == [.free])
            }
        }

        @Test func explicitLookupCancellationDuringCreationPreventsDispatch() async throws {
            let native = NativeCancellationFixture(holding: [.tokenCreation])
            try await native.withClient { client in
                let token = UUID()
                let lookup = Task {
                    try await client.findPhotoDuplicates(
                        queries: [.init(queryId: "fixture", name: "photo.jpg")], matchTypes: [.timeline],
                        sha1Provider: { _ in Data() }, cancellationToken: token, onResult: { _ in })
                }
                let creation = try #require(await native.heldTokenRequests.first { _ in true })
                await #expect(throws: CancellationError.self) {
                    try await client.findPhotoDuplicates(
                        queries: [.init(queryId: "fixture", name: "other.jpg")], matchTypes: [.timeline],
                        sha1Provider: { _ in Data() }, cancellationToken: token, onResult: { _ in })
                }
                #expect(native.createdTokens == 1)
                do {
                    try await client.cancelFindPhotoDuplicates(cancellationToken: token)
                } catch {
                    Issue.record("registered lookup could not be canceled: \(error)")
                }
                native.respond(creation, value: 42)
                await #expect(throws: CancellationError.self) { try await lookup.value }
                #expect(native.requests == [.free])
                await #expect(throws: ProtonDriveSDKError.self) {
                    try await client.cancelFindPhotoDuplicates(cancellationToken: token)
                }
            }
        }

        @Test func explicitLookupCancellationReportsNativeFailureAfterFree() async throws {
            let native = NativeCancellationFixture(holding: [.lookup, .tokenCancellation, .tokenFree])
            try await native.withClient { client in
                let token = UUID()
                let lookup = Task {
                    try await client.findPhotoDuplicates(
                        queries: [.init(queryId: "fixture", name: "photo.jpg")], matchTypes: [.timeline],
                        sha1Provider: { _ in Data() }, cancellationToken: token, onResult: { _ in })
                }
                _ = await native.lookupRequests.first { _ in true }
                let cancellation = Task { try await client.cancelFindPhotoDuplicates(cancellationToken: token) }
                var requests = native.heldTokenRequests.makeAsyncIterator()
                let cancel = try #require(await requests.next())
                native.respond(cancel, failure: true)
                let free = try #require(await requests.next())
                #expect(native.requests == [.lookup, .cancel, .free])
                native.acknowledgeFree(free)
                await #expect(throws: ProtonDriveSDKError.self) { try await cancellation.value }
                await #expect(throws: CancellationError.self) { try await lookup.value }
                #expect(native.requests == [.lookup, .cancel, .free, .freeResponse])
            }
        }

        @Test func explicitThumbnailCancellationAndDownloadReleaseTheSameNativeToken() async throws {
            let native = NativeCancellationFixture(holding: [.tokenCancellation, .tokenFree])
            let joins = AsyncStream<Void>.makeStream()
            try await EventEnumerationCancellationState.$willJoinRelease.withValue({ joins.continuation.yield() }) {
                try await native.withClient { client in
                    let token = UUID()
                    let download = startDownload(client, token: token)
                    _ = await native.thumbnailRequests.first { _ in true }
                    let cancellation = Task {
                        try await client.cancelPhotoThumbnailsDownload(cancellationToken: token)
                        #expect(native.requests.last == .freeResponse)
                    }
                    var tokenRequests = native.heldTokenRequests.makeAsyncIterator()
                    let cancel = try #require(await tokenRequests.next())
                    download.cancel()
                    let release = Task {
                        await #expect(throws: CancellationError.self) { try await download.value }
                        #expect(native.requests.last == .freeResponse)
                    }
                    var releaseJoins = joins.stream.makeAsyncIterator()
                    _ = await releaseJoins.next()
                    _ = await releaseJoins.next()
                    native.respond(cancel)
                    let free = try #require(await tokenRequests.next())
                    #expect(native.requests == [.thumbnails, .cancel, .free])
                    native.acknowledgeFree(free)
                    try await cancellation.value
                    await release.value
                    #expect(native.requests == [.thumbnails, .cancel, .free, .freeResponse])
                }
            }
        }

        @Test(arguments: [false, true])
        func taskCancellationBeforeDispatchReleasesOnlyACreatedToken(duringCreation: Bool) async throws {
            let native = NativeCancellationFixture(
                holding: duringCreation ? [.tokenCreation] : [], completesThumbnails: true)
            try await native.withClient { client in
                let download = Task {
                    if !duringCreation { withUnsafeCurrentTask { $0?.cancel() } }
                    try await client.downloadThumbnails(
                        revisionUids: [.init(volumeID: "volume", nodeID: "node", revisionID: "revision")],
                        type: .thumbnail, cancellationToken: UUID(), onThumbnailDownloaded: { _ in })
                }
                if duringCreation {
                    let creation = try #require(await native.heldTokenRequests.first { _ in true })
                    download.cancel()
                    native.respond(creation, value: 42)
                }
                await #expect(throws: CancellationError.self) { try await download.value }
                #expect(native.requests == (duringCreation ? [.free] : []))
                #expect(native.createdTokens == (duringCreation ? 1 : 0))
            }
        }

        @Test func taskFirstThumbnailCancellationIgnoresLateNativeCompletion() async throws {
            let native = NativeCancellationFixture(holding: [.tokenFree])
            try await native.withClient { client in
                let token = UUID()
                let download = startDownload(client, token: token)
                let request = try #require(await native.thumbnailRequests.first { _ in true })
                download.cancel()
                let free = try #require(await native.heldTokenRequests.first { _ in true })
                #expect(native.requests == [.thumbnails, .cancel, .free])
                await #expect(throws: ProtonDriveSDKError.self) {
                    try await client.cancelPhotoThumbnailsDownload(cancellationToken: token)
                }
                native.respond(request)
                native.acknowledgeFree(free)
                await #expect(throws: CancellationError.self) { try await download.value }
                #expect(native.requests == [.thumbnails, .cancel, .free, .freeResponse])
            }
        }

        @Test(arguments: [false, true])
        func nativeThumbnailCompletionReleasesWithoutCancel(fails: Bool) async throws {
            let native = NativeCancellationFixture(holding: [.tokenFree])
            try await native.withClient { client in
                let download = startDownload(client, token: UUID())
                let request = try #require(await native.thumbnailRequests.first { _ in true })
                native.respond(request, failure: fails)
                let free = try #require(await native.heldTokenRequests.first { _ in true })
                #expect(native.requests == [.thumbnails, .free])
                native.acknowledgeFree(free)
                if fails {
                    await #expect(throws: ProtonDriveSDKError.self) { try await download.value }
                } else {
                    try await download.value
                }
                #expect(native.requests == [.thumbnails, .free, .freeResponse])
            }
        }

        @Test func cancellationWhileFreeingACompletedThumbnailThrows() async throws {
            let native = NativeCancellationFixture(holding: [.tokenFree])
            try await native.withClient { client in
                let download = startDownload(client, token: UUID())
                let request = try #require(await native.thumbnailRequests.first { _ in true })
                native.respond(request)
                let free = try #require(await native.heldTokenRequests.first { _ in true })
                #expect(native.requests == [.thumbnails, .free])
                download.cancel()
                native.acknowledgeFree(free, failure: true)
                await #expect(throws: CancellationError.self) { try await download.value }
                #expect(native.requests == [.thumbnails, .free, .freeResponse])
            }
        }

        @Test func duplicateThumbnailUUIDReleasesTheExtraTokenWithoutDispatch() async throws {
            let native = NativeCancellationFixture(holding: [.firstThumbnailOnly])
            try await native.withClient { client in
                let token = UUID()
                let first = startDownload(client, token: token)
                let request = try #require(await native.thumbnailRequests.first { _ in true })
                await #expect(throws: CancellationError.self) { try await startDownload(client, token: token).value }
                #expect(native.requests == [.thumbnails, .free])
                native.respond(request)
                try await first.value
                #expect(native.requests == [.thumbnails, .free, .free])
            }
        }

        @Test func lateThumbnailCleanupKeepsTheReplacementRegistration() async throws {
            let native = NativeCancellationFixture()
            let releasing = AsyncStream<Void>.makeStream()
            let resume = AsyncStream<Void>.makeStream()
            try await native.withClient { client in
                let token = UUID()
                let first = Task {
                    try await DownloadThumbnailsManager.$beforeDownloadRelease.withValue({
                        releasing.continuation.yield()
                        _ = await resume.stream.first { _ in true }
                    }) {
                        try await client.downloadThumbnails(
                            revisionUids: [.init(volumeID: "volume", nodeID: "node", revisionID: "revision")],
                            type: .thumbnail, cancellationToken: token, onThumbnailDownloaded: { _ in })
                    }
                }
                var requests = native.thumbnailRequests.makeAsyncIterator()
                _ = await requests.next()
                try await client.cancelPhotoThumbnailsDownload(cancellationToken: token)
                _ = await releasing.stream.first { _ in true }
                let replacement = startDownload(client, token: token)
                _ = await requests.next()
                resume.continuation.yield()
                await #expect(throws: CancellationError.self) { try await first.value }
                do {
                    try await client.cancelPhotoThumbnailsDownload(cancellationToken: token)
                } catch {
                    Issue.record("replacement lost its cancellation registration: \(error)")
                    replacement.cancel()
                }
                await #expect(throws: CancellationError.self) { try await replacement.value }
                #expect(native.requests == [.thumbnails, .cancel, .free, .thumbnails, .cancel, .free])
            }
        }

        private func startDownload(_ client: EncryptedMemoriesClient, token: UUID) -> Task<Void, any Error> {
            Task {
                try await client.downloadThumbnails(
                    revisionUids: [.init(volumeID: "volume", nodeID: "node", revisionID: "revision")],
                    type: .thumbnail, cancellationToken: token, onThumbnailDownloaded: { _ in })
            }
        }
    }

    private final class NativeCancellationFixture: @unchecked Sendable {
        enum Hold { case tokenCreation, tokenCancellation, tokenFree, lookup, firstThumbnailOnly }
        enum Request: Equatable { case lookup, thumbnails, cancel, free, freeResponse }

        private let holding: Set<Hold>
        private let completesThumbnails: Bool
        private let held = AsyncStream<RegistryHandle>.makeStream()
        private let cancelled = AsyncStream<Void>.makeStream()
        private let downloading = AsyncStream<RegistryHandle>.makeStream()
        private let lookingUp = AsyncStream<Void>.makeStream()
        private let lock = NSLock()
        private var recorded: [Request] = []
        private var tokenCreations = 0

        init(holding: Set<Hold> = [], completesThumbnails: Bool = false) {
            self.holding = holding
            self.completesThumbnails = completesThumbnails
        }

        var heldTokenRequests: AsyncStream<RegistryHandle> { held.stream }
        var earlyCancellation: AsyncStream<Void> { cancelled.stream }
        var finishedEarlyCancellation: AsyncStream<Void>.Continuation { cancelled.continuation }
        var thumbnailRequests: AsyncStream<RegistryHandle> { downloading.stream }
        var lookupRequests: AsyncStream<Void> { lookingUp.stream }
        var requests: [Request] { lock.withLock { recorded } }
        var createdTokens: Int { lock.withLock { tokenCreations } }

        func withClient(_ operation: (EncryptedMemoriesClient) async throws -> Void) async throws {
            let session = DriveSession(
                session: ProtonSession(
                    uid: "fixture", accessToken: "fixture", refreshToken: "fixture", keyPassword: ""),
                store: SessionKeychainStore(service: "fixture"),
                accountCacheDirectory: FileManager.default.temporaryDirectory,
                urlProtocolClasses: [StubURLProtocol.self])
            let dispatch: @Sendable (Data, RegistryHandle) -> Void = { self.dispatch($0, handle: $1) }
            try await SDKRequestHandler.$dispatchOverride.withValue(dispatch) {
                let client = try await EncryptedMemoriesClient.testClient(
                    session: session, governor: ProtonRequestGovernor(), protocols: [StubURLProtocol.self])
                do {
                    try await operation(client)
                } catch {
                    await client.shutdown()
                    throw error
                }
                await client.shutdown()
            }
        }

        private func dispatch(_ bytes: Data, handle: RegistryHandle) {
            let request = try! Proton_Drive_Sdk_Request(serializedBytes: bytes)
            switch request.payload {
            case .drivePhotosClientCreate:
                respond(handle, value: 17)
            case .cancellationTokenSourceCreate:
                let creation = lock.withLock {
                    tokenCreations += 1
                    return tokenCreations
                }
                if holding.contains(.tokenCreation), creation == 1 {
                    held.continuation.yield(handle)
                } else {
                    respond(handle, value: 41 + Int64(creation))
                }
            case .drivePhotosClientFindDuplicates:
                lock.withLock { recorded.append(.lookup) }
                if holding.contains(.lookup) {
                    lookingUp.continuation.yield()
                } else {
                    respond(handle)
                }
            case .drivePhotosClientEnumerateThumbnails:
                let first = lock.withLock {
                    let first = !recorded.contains(.thumbnails)
                    recorded.append(.thumbnails)
                    return first
                }
                if completesThumbnails || (holding.contains(.firstThumbnailOnly) && !first) {
                    respond(handle)
                } else {
                    downloading.continuation.yield(handle)
                }
            case .cancellationTokenSourceCancel:
                let first = lock.withLock {
                    let first = !recorded.contains(.cancel)
                    recorded.append(.cancel)
                    return first
                }
                if holding.contains(.tokenCancellation), first {
                    held.continuation.yield(handle)
                } else {
                    respond(handle)
                }
            case .cancellationTokenSourceFree:
                lock.withLock { recorded.append(.free) }
                if holding.contains(.tokenFree) {
                    held.continuation.yield(handle)
                } else {
                    respond(handle)
                }
            default:
                respond(handle)
            }
        }

        func acknowledgeFree(_ handle: RegistryHandle, failure: Bool = false) {
            lock.withLock { recorded.append(.freeResponse) }
            respond(handle, failure: failure)
        }

        func respond(_ handle: RegistryHandle, value: Int64? = nil, failure: Bool = false) {
            var response = Proton_Drive_Sdk_Response()
            if failure {
                response.error = .with {
                    $0.domain = .undefined
                    $0.type = "fixture-cancel"
                    $0.message = "native cancellation failed"
                }
            } else if let value {
                response.value = try! Google_Protobuf_Any(message: Google_Protobuf_Int64Value(value))
            }
            let bytes = ByteArray(data: try! response.serializedData())
            defer { bytes.deallocate() }
            sdkResponseCallbackWithState(handle, bytes)
        }
    }
#endif
