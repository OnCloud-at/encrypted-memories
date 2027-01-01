import Foundation
import PhotosCore
import ProtonAuth
import ProtonDriveSDK
import Testing

@testable import ProtonDriveBackend

/// Drives the account-data producer into the classifier used by AppModel's Retry decision.
/// This does not instantiate DriveSDKBridge, AppModel or the native error view.
@Suite("Account-data refresh Retry decision", .serialized)
struct AccountDataRefreshRetryTests {
    @Test(arguments: [
        AccountDataRefreshFixture.RefreshReply.http(503), .http(429), .transport(.timedOut),
        .malformed, .missingToken,
    ])
    func aTemporaryOrUnclearRefreshFailureKeepsRetry(reply: AccountDataRefreshFixture.RefreshReply) async throws {
        let fixture = try AccountDataRefreshFixture(refresh: reply)
        defer { fixture.close() }

        let error = try await accountDataFailure(fixture)

        #expect(LibraryOpenFailurePresentation(for: error).isRetryable)
        #expect(error.localizedDescription.isEmpty, "the existing library-open title needs no technical detail")
        #expect(fixture.session.current == fixture.initial)
        #expect(fixture.session.authorization().generation == 0)
        #expect(try fixture.store.load() == fixture.initial)
        #expect(fixture.keychain.saveAttempts == 1, "only the initial synthetic session was saved")
    }

    @Test func aRejectedRefreshHidesRetry() async throws {
        let fixture = try AccountDataRefreshFixture(refresh: .http(401))
        defer { fixture.close() }

        let error = try await accountDataFailure(fixture)

        #expect(!LibraryOpenFailurePresentation(for: error).isRetryable)
        #expect(fixture.session.current == fixture.initial)
        #expect(try fixture.store.load() == fixture.initial)
    }

    @Test func anAddressesRefreshFailureKeepsRetry() async throws {
        let fixture = try AccountDataRefreshFixture(
            refresh: .http(503), rejectedAccountPath: AccountDataRefreshFixture.addressesPath)
        defer { fixture.close() }

        let error = try await accountDataFailure(fixture)

        #expect(LibraryOpenFailurePresentation(for: error).isRetryable)
        #expect(error.localizedDescription.isEmpty)
        #expect(fixture.session.current == fixture.initial)
        #expect(try fixture.store.load() == fixture.initial)
    }

    @Test func a401AfterSuccessfulRefreshHidesRetry() async throws {
        let fixture = try AccountDataRefreshFixture(refresh: .success, rejectRenewedToken: true)
        defer { fixture.close() }

        let error = try await accountDataFailure(fixture)

        #expect(!LibraryOpenFailurePresentation(for: error).isRetryable)
        #expect(
            fixture.authorizations(for: AccountDataRefreshFixture.usersPath) == [
                "Bearer fixture-expired-access", "Bearer fixture-renewed-access",
            ])
        #expect(fixture.session.authorization().generation == 1)
        #expect(try fixture.store.load() == fixture.session.current)
    }

    @Test func aFailedSessionSaveKeepsRetryWithoutPublishingCredentials() async throws {
        let fixture = try AccountDataRefreshFixture(refresh: .success)
        defer { fixture.close() }
        fixture.keychain.rejectSaves()

        let error = try await accountDataFailure(fixture)

        #expect(LibraryOpenFailurePresentation(for: error).isRetryable)
        #expect(fixture.keychain.saveAttempts == 2, "the refresh reached the real session store")
        #expect(fixture.session.current == fixture.initial)
        #expect(fixture.session.authorization().generation == 0)
        #expect(try fixture.store.load() == fixture.initial)
    }

    @Test func aLaterAccountOpenSucceedsWithTheSameSessionAfterATransportFailure() async throws {
        let fixture = try AccountDataRefreshFixture(refresh: .transport(.timedOut))
        defer { fixture.close() }
        let error = try await accountDataFailure(fixture)
        #expect(LibraryOpenFailurePresentation(for: error).isRetryable)

        fixture.setRefreshReply(.success)
        _ = try await fixture.session.fetchAccountData()

        #expect(fixture.requestCount(for: AccountDataRefreshFixture.refreshPath) == 2)
        #expect(fixture.session.current.accessToken == "fixture-renewed-access")
        #expect(fixture.session.current.refreshToken == "fixture-renewed-refresh")
        #expect(fixture.session.authorization().generation == 1)
        #expect(try fixture.store.load() == fixture.session.current)
        #expect(await fixture.session.cachedAccountData() != nil)
    }

    @Test func credentialsArePersistedBeforePublicationAndAnOldGenerationDoesNotRefreshAgain() async throws {
        let fixture = try AccountDataRefreshFixture(refresh: .success)
        defer { fixture.close() }
        fixture.keychain.observeSaves { data in
            let replacement = try JSONDecoder().decode(ProtonSession.self, from: data)
            #expect(replacement.accessToken == "fixture-renewed-access")
            #expect(fixture.session.current == fixture.initial)
            #expect(fixture.session.authorization().generation == 0)
            #expect(try fixture.store.load() == fixture.initial)
        }
        fixture.keychain.observeVerification {
            #expect(fixture.session.current == fixture.initial)
            #expect(fixture.session.authorization().generation == 0)
        }

        _ = try await fixture.session.fetchAccountData()

        #expect(fixture.keychain.saveAttempts == 2)
        #expect(
            fixture.keychain.verifiedSaves == 1,
            "the real session store read back the replacement before publication")
        #expect(try fixture.store.load() == fixture.session.current)
        #expect(fixture.session.authorization().generation == 1)
        #expect(await fixture.session.refreshToken(after: 0) == .refreshed)
        #expect(fixture.requestCount(for: AccountDataRefreshFixture.refreshPath) == 1)
    }

    @Test(arguments: [
        (AccountDataRefreshFixture.RefreshReply.transport(.networkConnectionLost), FailureCause.network),
        (.http(503), .serviceTemporary),
        (.http(401), .authentication),
    ])
    func aSharedAlbumReadKeepsTheRefreshOutcome(
        reply: AccountDataRefreshFixture.RefreshReply, cause: FailureCause
    ) async throws {
        let fixture = try AccountDataRefreshFixture(refresh: reply, rejectsDriveRequests: true)
        defer { fixture.close() }
        let client = try await EncryptedMemoriesClient.testClient(
            session: fixture.session, governor: fixture.session.requestGovernor,
            protocols: [AccountDataRefreshHTTP.self])
        let catalog = SDKAlbumCatalogBackend(client: client)

        let failure = await fixture.failure {
            _ = try await catalog.librarySourceItems(for: .init(volumeID: "shared-volume", nodeID: "album"))
        }
        let error = try #require(failure as? ProtonDriveSDKError)
        let rejected = cause == .authentication
        #expect(LibraryOpenFailurePresentation(for: error).isRetryable == !rejected)
        #expect(ProtonFailureClassifier.isUnauthorized(error) == rejected)
        #expect(ProtonFailureClassifier.requestFailure(error) == cause)
        #expect(error.underlyingHTTPNetworkError?.httpCode != 401)
        #expect(fixture.requestCount(for: AccountDataRefreshFixture.refreshPath) == 1)
        #expect(fixture.session.current == fixture.initial)
        #expect(try fixture.store.load() == fixture.initial)
    }

    @Test func anSDKWriteStillReceivesTheOriginal401AfterATemporaryRefreshFailure() async throws {
        let fixture = try AccountDataRefreshFixture(refresh: .http(503), rejectsDriveRequests: true)
        defer { fixture.close() }
        let client = SDKHttpClient(
            driveSession: fixture.session, requestGovernor: fixture.session.requestGovernor,
            urlProtocolClasses: [AccountDataRefreshHTTP.self])

        let response = try await client.requestDriveApi(
            method: "POST", relativePath: "/drive/tests/open", content: Data(), headers: []
        ).get()

        #expect(response.statusCode == 401)
        #expect(response.data == Data(AccountDataRefreshFixture.unauthorizedBody.utf8))
        #expect(fixture.requestCount(for: "/drive/tests/open") == 1)

        let sdk = try await EncryptedMemoriesClient.testClient(
            session: fixture.session, governor: fixture.session.requestGovernor,
            protocols: [AccountDataRefreshHTTP.self])
        let catalog = SDKAlbumCatalogBackend(client: sdk)
        let failure = await fixture.failure {
            try await catalog.leaveSharedAlbum(.init(volumeID: "shared-volume", nodeID: "album"))
        }
        let error = try #require(failure as? ProtonDriveSDKError)
        #expect(error.underlyingHTTPNetworkError?.httpCode == 401)
        #expect(!ProtonFailureClassifier.isUnauthorized(error))
        #expect(fixture.driveWriteCount == 2, "one direct POST and one native write, with no replay")
        #expect(fixture.requestCount(for: AccountDataRefreshFixture.refreshPath) == 2)
        #expect(fixture.session.current == fixture.initial)
    }

    @Test(arguments: [
        (AccountDataRefreshFixture.RefreshReply.transport(.networkConnectionLost), FailureCause.network, false),
        (.http(503), .serviceTemporary, false),
        (.http(401), .authentication, false),
        (.http(503), .serviceTemporary, true),
    ])
    func aPhotosReadKeepsTheRefreshOutcome(
        reply: AccountDataRefreshFixture.RefreshReply, cause: FailureCause, lowercaseMethod: Bool
    ) async throws {
        let fixture = try AccountDataRefreshFixture(refresh: reply)
        defer { fixture.close() }
        let error = try #require(
            await fixture.failure {
                if lowercaseMethod {
                    _ = try await fixture.session.send(AccountDataRefreshFixture.photosPath, method: "get")
                } else {
                    _ = try await fixture.session.fetchPhotosList(volumeID: "fixture-volume")
                }
            })

        let readCause = ProtonFailureClassifier.requestFailure(error)
        #expect(readCause == cause)
        let failure = WholeLibraryLoadFailure(
            message: LibraryLoadFailureMessage.message(for: error), cause: readCause ?? .unknown)
        #expect(failure.canRetry == (cause != .authentication))
        #expect((failure.message == LibraryLoadFailureMessage.rejectedSession) == (cause == .authentication))
        #expect(fixture.requestCount(for: AccountDataRefreshFixture.photosPath) == 1)
        #expect(fixture.requestCount(for: AccountDataRefreshFixture.refreshPath) == 1)
        #expect(fixture.session.current == fixture.initial)
        #expect(try fixture.store.load() == fixture.initial)

        if cause != .authentication {
            fixture.setRefreshReply(.success)
            #expect(try await fixture.session.fetchPhotosList(volumeID: "fixture-volume").isEmpty)
            #expect(fixture.requestCount(for: AccountDataRefreshFixture.refreshPath) == 2)
        }
    }

    @Test func aCancelledAccountOpenDoesNotStartARefreshOrPublishCredentials() async throws {
        let fixture = try AccountDataRefreshFixture(refresh: .success)
        defer { fixture.close() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await fixture.failure { _ = try await fixture.session.fetchAccountData() }
        }

        let error = try #require(await task.value)

        #expect(FailureCancellation.isCancellation(error))
        #expect(fixture.requestCount(for: AccountDataRefreshFixture.refreshPath) == 0)
        #expect(fixture.session.current == fixture.initial)
        #expect(fixture.session.authorization().generation == 0)
        #expect(try fixture.store.load() == fixture.initial)
    }

    private func accountDataFailure(_ fixture: AccountDataRefreshFixture) async throws -> any Error {
        let error = try #require(await fixture.failure { _ = try await fixture.session.fetchAccountData() })
        #expect(fixture.requestCount(for: AccountDataRefreshFixture.refreshPath) == 1)
        let firstAuthorization = fixture.authorizations(for: AccountDataRefreshFixture.usersPath).first ?? nil
        #expect(firstAuthorization == "Bearer fixture-expired-access")
        #expect(await fixture.session.cachedAccountData() == nil, "the open has no readable account-cache fallback")
        return error
    }
}
