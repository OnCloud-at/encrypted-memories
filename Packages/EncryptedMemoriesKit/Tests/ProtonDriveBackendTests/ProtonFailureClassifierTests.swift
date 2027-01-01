import Foundation
import PhotosCore
import ProtonAuth
import Testing
import UploadCore

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

@Suite struct ProtonFailureClassifierTests {
    @Test(arguments: [
        (200, ProtonFailureClassifier.HTTPStatus.unproven), (304, .unproven), (399, .unproven),
        (400, .serviceRejection), (401, .unproven), (403, .unproven), (404, .serviceRejection),
        (408, .temporary), (409, .unproven), (410, .serviceRejection), (413, .serviceRejection),
        (422, .serviceRejection),
        (423, .temporary),
        (425, .temporary),
        (429, .temporary), (499, .serviceRejection), (500, .temporary), (503, .temporary), (599, .temporary),
        (600, .unproven),
    ])
    func everyStatusHasOneMeaning(code: Int, expected: ProtonFailureClassifier.HTTPStatus) {
        #expect(ProtonFailureClassifier.httpStatus(code) == expected)
    }

    /// An error of the request or of the session says nothing about the item that the request named: the connection,
    /// a temporary answer, and refused credentials (HTTP 401, a failed authentication of the transport). An error
    /// that names one node, a permission answer (403), a conflict (409), a final refusal and a cancellation say
    /// something else.
    @Test(arguments: [false, true])
    func onlyAnErrorOfTheRequestOrTheSessionEndsAnItemRead(wrapped: Bool) {
        func wrap(_ proto: Proton_Drive_Sdk_Error) -> ProtonDriveSDKError {
            ProtonDriveSDKError(protoError: wrapped ? ProtonFailureTestFixture.wrapped(proto) : proto)
        }
        func sdk(
            _ domain: Proton_Drive_Sdk_ErrorDomain, type: String, primary: Int? = nil, secondary: Int? = nil
        )
            -> ProtonDriveSDKError
        {
            wrap(
                Proton_Drive_Sdk_Error.with {
                    $0.type = type
                    $0.domain = domain
                    $0.message = "fixture"
                    if let primary { $0.primaryCode = Int64(primary) }
                    if let secondary { $0.secondaryCode = Int64(secondary) }
                })
        }
        let requestLevel: [any Error] =
            [
                URLError(.notConnectedToInternet), URLError(.timedOut), URLError(.networkConnectionLost),
                NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost),
                UploadCore.UploadError.transport(code: NSURLErrorTimedOut, message: "fixture"),
                sdk(.network, type: NSURLErrorDomain, primary: NSURLErrorTimedOut),
                sdk(
                    .network, type: "fixture-socket", primary: 10054,
                    secondary: ProtonDriveSDKSocketNetworkError.SocketErrorType.connectionReset.rawValue),
                sdk(
                    .transport, type: "fixture-http",
                    primary: ProtonDriveSDKHTTPNetworkError.HttpErrorType.connectionError.rawValue),
            ]
            + [408, 423, 425, 429, 500, 503].flatMap { code -> [any Error] in
                [
                    ProtonAuthError.apiError(code: code, message: "fixture"),
                    ProtonFailureTestFixture.api(httpCode: code, wrapped: wrapped),
                    ProtonFailureTestFixture.api(httpCode: code, wrapped: wrapped, httpTransport: true),
                ]
            }
            + [
                // The session: Proton refused the credentials. HTTP 401 of the API, the transport that fails its
                // authentication, and the same answer of the app's own API client.
                ProtonFailureTestFixture.api(httpCode: 401, wrapped: wrapped),
                ProtonFailureTestFixture.api(httpCode: nil, wrapped: wrapped, httpTransport: true),
                ProtonAuthError.apiError(code: 401, message: "fixture"),
            ]
        for error in requestLevel {
            #expect(ProtonFailureClassifier.isRequestLevelFailure(error), "\(error) must end an item read")
        }
        let other: [any Error] =
            [
                URLError(.badURL), URLError(.cancelled), CancellationError(), UploadCore.UploadError.backend("fixture"),
                NSError(domain: "Other", code: NSURLErrorTimedOut),
                sdk(.cryptography, type: "fixture-key"), sdk(.businessLogic, type: "fixture-state"),
                sdk(.dataIntegrity, type: "fixture-node"), sdk(.successfulCancellation, type: "fixture-cancel"),
            ]
            + [400, 403, 404, 409, 422, nil].flatMap { code -> [any Error] in
                [ProtonFailureTestFixture.api(httpCode: code, wrapped: wrapped)]
            }
        for error in other {
            #expect(!ProtonFailureClassifier.isRequestLevelFailure(error), "\(error) must refuse the item")
        }
    }

    @Test func onlyTransientWrappedURLFailuresCanWakeAReadOnReconnect() {
        func wrapped(_ code: URLError.Code) -> ProtonDriveSDKError {
            let url = Proton_Drive_Sdk_Error.with {
                $0.type = NSURLErrorDomain
                $0.domain = .network
                $0.message = "fixture"
                $0.primaryCode = Int64(code.rawValue)
            }
            return ProtonDriveSDKError(protoError: ProtonFailureTestFixture.wrapped(url))
        }
        let networkConnectionLost = wrapped(.networkConnectionLost)
        #expect(
            ProtonFailureClassifier.readRequestFailure(
                networkConnectionLost, cause: ProtonFailureClassifier.requestFailure(networkConnectionLost)) == .network
        )
        let serverCertificateUntrusted = wrapped(.serverCertificateUntrusted)
        #expect(
            ProtonFailureClassifier.readRequestFailure(
                serverCertificateUntrusted, cause: ProtonFailureClassifier.requestFailure(serverCertificateUntrusted))
                != .network)
        let userAuthenticationRequired = wrapped(.userAuthenticationRequired)
        #expect(
            ProtonFailureClassifier.readRequestFailure(
                userAuthenticationRequired, cause: ProtonFailureClassifier.requestFailure(userAuthenticationRequired))
                == .authentication)
        let failedHandshake = URLError(.secureConnectionFailed)
        #expect(
            ProtonFailureClassifier.readRequestFailure(
                failedHandshake, cause: ProtonFailureClassifier.requestFailure(failedHandshake)) != .network)
    }

    @Test(arguments: [false, true])
    func onlyAProvenAPIRejectionBecomesAServiceRejection(wrapped: Bool) {
        func mapped(_ code: Int?) -> UploadCore.UploadError? {
            ProtonFailureClassifier.uploadError(
                from: ProtonFailureTestFixture.api(httpCode: code, wrapped: wrapped), filename: "a.jpg")
                as? UploadCore.UploadError
        }
        #expect(mapped(422) == .serviceRejected(code: 422))
        #expect(mapped(400) == .serviceRejected(code: 400))
        for temporary in [408, 423, 425, 429, 503] {
            guard case .retryableBackend(let code, _)? = mapped(temporary), code == temporary else {
                Issue.record("HTTP \(temporary) must stay a temporary failure")
                continue
            }
        }
        for unproven in [401, 403, 409, nil] {
            guard case .backend? = mapped(unproven) else {
                Issue.record("HTTP \(String(describing: unproven)) must stay a backend failure")
                continue
            }
        }
    }

    @Test(arguments: [false, true])
    func transport423And425AreTemporary(wrapped: Bool) {
        for status in [423, 425] {
            let failure = ProtonFailureTestFixture.api(httpCode: status, wrapped: wrapped, httpTransport: true)
            #expect(failure.underlyingHTTPNetworkError?.httpCode == status)
            let mapped =
                ProtonFailureClassifier.uploadError(from: failure, filename: "a.jpg") as? UploadCore.UploadError
            guard case .retryableBackend(let code, _)? = mapped else {
                Issue.record("HTTP transport \(status) must be temporary")
                continue
            }
            #expect(code == status)
        }
    }

    @Test func aServiceRejectionNeverShowsTheServerText() {
        let error = ProtonFailureClassifier.uploadError(
            from: ProtonFailureTestFixture.api(httpCode: 422, wrapped: false), filename: "a.jpg")
        let description = (error as? LocalizedError)?.errorDescription ?? ""
        #expect(description == L10n.string("backup.fail_reason_generic"))
        #expect(!description.contains("PRIVATE"))
    }
}
