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
        @Test func cancelingBeforeTheLookupTokenExistsPreventsDispatch() async throws {
            let native = NativeCancellationFixture(holding: .tokenCreation)
            try await native.withClient { client in
                let operation = Task {
                    try await SDKCancellableOperation.run { token in
                        try await client.findPhotoDuplicates(
                            queries: [.init(queryId: "fixture", name: "photo.jpg")], matchTypes: [.timeline],
                            sha1Provider: { _ in Data() }, cancellationToken: token, onResult: { _ in })
                    } cancel: { token in
                        try? await client.cancelFindPhotoDuplicates(cancellationToken: token)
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

        @Test func explicitThumbnailCancellationAndDownloadReleaseTheSameNativeToken() async throws {
            let native = NativeCancellationFixture(holding: .tokenCancellation)
            try await native.withClient { client in
                let token = UUID()
                let download = Task {
                    try await client.downloadThumbnails(
                        revisionUids: [.init(volumeID: "volume", nodeID: "node", revisionID: "revision")],
                        type: .thumbnail, cancellationToken: token, onThumbnailDownloaded: { _ in })
                }
                _ = await native.thumbnailRequests.first { _ in true }
                let cancellation = Task { try await client.cancelPhotoThumbnailsDownload(cancellationToken: token) }
                let request = try #require(await native.heldTokenRequests.first { _ in true })
                download.cancel()
                native.respond(request)

                try await cancellation.value
                await #expect(throws: CancellationError.self) { try await download.value }
                #expect(native.requests == [.thumbnails, .cancel, .free])
            }
        }
    }

    private final class NativeCancellationFixture: @unchecked Sendable {
        enum Hold { case tokenCreation, tokenCancellation }
        enum Request: Equatable { case lookup, thumbnails, cancel, free }

        private let holding: Hold
        private let held = AsyncStream<RegistryHandle>.makeStream()
        private let cancelled = AsyncStream<Void>.makeStream()
        private let downloading = AsyncStream<Void>.makeStream()
        private let lock = NSLock()
        private var recorded: [Request] = []

        init(holding: Hold) { self.holding = holding }

        var heldTokenRequests: AsyncStream<RegistryHandle> { held.stream }
        var earlyCancellation: AsyncStream<Void> { cancelled.stream }
        var finishedEarlyCancellation: AsyncStream<Void>.Continuation { cancelled.continuation }
        var thumbnailRequests: AsyncStream<Void> { downloading.stream }
        var requests: [Request] { lock.withLock { recorded } }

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
                if holding == .tokenCreation {
                    held.continuation.yield(handle)
                } else {
                    respond(handle, value: 42)
                }
            case .drivePhotosClientFindDuplicates:
                lock.withLock { recorded.append(.lookup) }
                respond(handle)
            case .drivePhotosClientEnumerateThumbnails:
                lock.withLock { recorded.append(.thumbnails) }
                downloading.continuation.yield()
            case .cancellationTokenSourceCancel:
                let first = lock.withLock {
                    let first = !recorded.contains(.cancel)
                    recorded.append(.cancel)
                    return first
                }
                if holding == .tokenCancellation, first {
                    held.continuation.yield(handle)
                } else {
                    respond(handle)
                }
            case .cancellationTokenSourceFree:
                lock.withLock { recorded.append(.free) }
                respond(handle)
            default:
                respond(handle)
            }
        }

        func respond(_ handle: RegistryHandle, value: Int64? = nil) {
            var response = Proton_Drive_Sdk_Response()
            if let value {
                response.value = try! Google_Protobuf_Any(message: Google_Protobuf_Int64Value(value))
            }
            let bytes = ByteArray(data: try! response.serializedData())
            defer { bytes.deallocate() }
            sdkResponseCallbackWithState(handle, bytes)
        }
    }
#endif
