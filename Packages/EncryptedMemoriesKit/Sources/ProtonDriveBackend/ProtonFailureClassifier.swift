import Foundation
import PhotosCore
import ProtonAuth
import ProtonDriveSDK
import UploadCore

/// Shares Proton failure classification across backend call sites.
enum ProtonFailureClassifier {
    /// What an HTTP status of a Proton answer proves about a repeat of the same request.
    enum HTTPStatus: Equatable, Sendable {
        /// A later attempt can get another answer: 408, 423, 425, 429 and 5xx.
        case temporary
        /// Proton refused the request itself, so a repeat gets the same answer: every 4xx other than 401, 403, 408,
        /// 409, 423, 425 and 429. This list is an assumption from HTTP semantics: 401 and 403 depend on the session
        /// and its rights, and 409 on state that can change. No Proton server documentation confirms it.
        case serviceRejection
        /// Any other code proves neither.
        case unproven
    }

    static func httpStatus(_ code: Int) -> HTTPStatus {
        switch code {
        case 408, 423, 425, 429, 500...599: .temporary
        case 401, 403, 409: .unproven
        case 400...499: .serviceRejection
        default: .unproven
        }
    }

    /// Related-file transfer stops at the first SDK cancellation or URL error in the chain.
    static func relatedTransferSignal(_ error: any Error) -> (any Error)? {
        firstSDKValue(error) { current -> (any Error)? in
            if current.domain == .successfulCancellation { return CancellationError() }
            if current.domain == .network, current.type == NSURLErrorDomain, let code = current.primaryCode {
                return URLError(URLError.Code(rawValue: code))
            }
            return nil
        }
    }

    /// Dedupe searches the whole chain for cancellation, even past a different URL error.
    static func containsSDKCancellation(_ error: any Error) -> Bool {
        firstSDKValue(error) { current -> Bool? in
            if current.domain == .successfulCancellation
                || (current.domain == .network && current.type == NSURLErrorDomain
                    && current.primaryCode == NSURLErrorCancelled)
            {
                return true
            }
            return nil
        } ?? false
    }

    /// Whether an error belongs to the request or to the session, not to the one item that the request named. The
    /// rule: an error of the request or the session ends a read of items and refuses none of them, because the same
    /// read can succeed later; an error that names one node refuses that item. It holds for:
    /// - a failure of the connection: a URL error with a transient code (`BackupSyncRunner.isTransientNetwork`), an SDK
    ///   error of the network domain with a URL error code, an SDK socket or HTTP transport failure;
    /// - a temporary answer: an HTTP status that `httpStatus` calls temporary (408, 423, 425, 429, 5xx);
    /// - refused credentials: HTTP 401, and a transport that fails its authentication.
    /// Everything else names a node or says nothing about the request: a permission answer (403), a conflict (409),
    /// a final refusal (other 4xx), an API answer without an HTTP status, a key or decode error. Cancellation is no
    /// failure of the request. The errors of the app's own HTTP client (domain "EncryptedMemories.SDKHttpClient")
    /// reach this function only as the native core wraps them; the wrapped form is not verified, so they are not
    /// named here.
    static func isRequestLevelFailure(_ error: any Error) -> Bool {
        requestFailure(error) != nil
    }

    static func temporaryAPIError(_ error: any Error) -> UploadCore.UploadError? {
        guard case .apiError(let code, let message)? = error as? ProtonAuthError, httpStatus(code) == .temporary
        else { return nil }
        return .retryableBackend(code: code, message: message)
    }

    static func readRequestFailure(_ error: any Error, cause: FailureCause?) -> FailureCause? {
        guard cause == .network else { return cause }
        let direct = error as NSError
        let url =
            direct.domain == NSURLErrorDomain
            ? direct
            : (relatedTransferSignal(error) as? URLError).map {
                $0 as NSError
            }
        guard let url else { return cause }
        switch url.code {
        case NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication:
            return .authentication
        default:
            return ConnectionLossWait.isConnectionFailure(url) || url.code == NSURLErrorTimedOut ? .network : .unknown
        }
    }

    static func requestFailure(_ error: any Error) -> FailureCause? {
        if isUnauthorized(error) { return .authentication }
        if let refresh = error as? AccountDataRefreshError { return refresh.failureCause }
        let sdkRefresh = firstSDKValue(error) { sdkError -> AccountDataRefreshError? in
            guard sdkError.type == AccountDataRefreshError.errorDomain, let code = sdkError.primaryCode
            else { return nil }
            return AccountDataRefreshError(rawValue: code)
        }
        if let sdkRefresh { return sdkRefresh.failureCause }
        if let temporary = temporaryAPIError(error) { return temporary.failureCause }
        if case .timedOut? = error as? ProtonAuthError { return .network }
        if (error as? ProtonDriveSDKError)?.underlyingHTTPNetworkError?.errorType == .userAuthenticationError {
            return .authentication
        }
        if BackupSyncRunner.isTransientNetwork(error) || relatedTransferSignal(error) is URLError { return .network }
        let mapped = uploadError(from: error, filename: "")
        if let upload = mapped as? UploadCore.UploadError, case .retryableBackend = upload {
            return upload.failureCause
        }
        return BackupSyncRunner.isTransientNetwork(mapped) ? .network : nil
    }

    /// Every 4xx answer that is not temporary (408, 423, 425, 429) is final for batch writes and pending remote effects.
    static func isFinal(_ error: any Error) -> Bool {
        guard case .apiError(let code, _)? = error as? ProtonAuthError else { return false }
        return (400...499).contains(code) && httpStatus(code) != .temporary
    }

    /// Only the outer SDK error counts as cancellation.
    static func isSDKCancellation(_ error: any Error) -> Bool {
        (error as? ProtonDriveSDKError)?.domain == .successfulCancellation
    }

    static func isUnauthorized(_ error: any Error) -> Bool {
        if case .apiError(let code, _)? = error as? ProtonAuthError { return code == 401 }
        if (error as? ProtonDriveSDKError)?.underlyingAPINetworkError?.httpCode == 401 { return true }
        let rejectedRefresh = SDKHttpClient.rejectedReadRefresh
        return firstSDKValue(error) { sdkError in
            sdkError.type == rejectedRefresh.domain && sdkError.primaryCode == rejectedRefresh.code ? true : nil
        } ?? false
    }

    /// Device enumeration only accepts a status from the outer SDK API error.
    static func rootAPIHTTPCode(_ error: any Error) -> Int? {
        (error as? ProtonDriveSDKError)?.asAPINetworkError?.httpCode
    }

    static func fileSystemError(_ error: any Error) -> ProtonDriveSDKError.FileSystemErrorCode? {
        (error as? ProtonDriveSDKError)?.underlyingFileSystemErrorCode
    }

    /// Preserve the SDK's typed failure domain at the Core boundary. URL/socket failures retry as network problems.
    /// HTTP 408, 423, 425, 429 and 5xx retry as temporary service failures. A proven API refusal becomes serviceRejected
    /// without the server text; other API answers keep backend(message).
    static func uploadError(from error: any Error, filename: String) -> any Error {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return UploadCore.UploadError.transport(code: nsError.code, message: message)
        }
        guard let sdkError = error as? ProtonDriveSDKError else {
            return UploadCore.UploadError.backend(message)
        }
        // A file of the same name exists and is no draft: the SDK resolves a draft conflict itself (#1648).
        if let conflict = firstSDKValue(error, map: { $0.additionalErrorData as? NodeNameConflictErrorData }),
            !conflict.isFileDraft
        {
            return UploadCore.UploadRemoteNameConflictError(message: message)
        }
        if let fileSystemError = fileSystemError(error),
            let mapped = uploadFileSystemError(fileSystemError, filename: filename)
        {
            return mapped
        }
        if sdkError.underlyingSocketNetworkError != nil {
            return UploadCore.UploadError.transport(code: NSURLErrorNetworkConnectionLost, message: message)
        }
        if let transport = sdkError.underlyingHTTPNetworkError {
            if let code = transport.httpCode, httpStatus(code) == .temporary {
                return UploadCore.UploadError.retryableBackend(code: code, message: message)
            }
            switch transport.errorType {
            case .userAuthenticationError, .configurationLimitExceeded:
                return UploadCore.UploadError.backend(message)
            default:
                return UploadCore.UploadError.transport(code: NSURLErrorNetworkConnectionLost, message: message)
            }
        }
        if let code = sdkError.underlyingAPINetworkError?.httpCode {
            switch httpStatus(code) {
            case .temporary: return UploadCore.UploadError.retryableBackend(code: code, message: message)
            case .serviceRejection: return UploadCore.UploadError.serviceRejected(code: code)
            case .unproven: break
            }
        }
        return UploadCore.UploadError.backend(message)
    }

    /// Maps SDK 0.25's normalized local-file failures into the existing queue domains. In particular, low disk
    /// space reuses the backup runner's durable resource-pressure policy.
    static func uploadFileSystemError(
        _ code: ProtonDriveSDKError.FileSystemErrorCode, filename: String
    ) -> (any Error)? {
        switch code {
        case .notFound: UploadCore.UploadError.fileMissing(filename)
        case .permissionDenied: UploadCore.UploadError.permissionDenied(filename)
        case .outOfSpace: BackupTempFileStore.BackupTempFileError.diskBudgetExceeded
        case .unknown: nil
        }
    }

    private static func firstSDKValue<Value>(
        _ error: any Error, map: (ProtonDriveSDKError) -> Value?
    ) -> Value? {
        var sdkError = error as? ProtonDriveSDKError
        while let current = sdkError {
            if let value = map(current) { return value }
            sdkError = current.innerError
        }
        return nil
    }
}
