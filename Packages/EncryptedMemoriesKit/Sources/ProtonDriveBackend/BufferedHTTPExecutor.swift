import Foundation
import PhotosCore

/// Shared admission, buffered transport and independent one-shot HTTP retry budgets.
enum BufferedHTTPExecutor {
    struct Request: Sendable {
        let request: URLRequest
        let credentialGeneration: UInt64
    }

    struct Response: Sendable {
        let data: Data
        let response: HTTPURLResponse
    }

    enum Failure: Error {
        case invalidResponse
    }

    static func isReadMethod(_ method: String) -> Bool {
        switch method.uppercased() {
        case "GET", "HEAD": true
        default: false
        }
    }

    static func perform(
        _ initial: Request,
        urlSession: URLSession,
        governor: ProtonRequestGovernor,
        label: ProtonRequestLabel,
        retryOn401: Bool,
        retryOn429: Bool,
        repeatsUnstartedWrites: Bool = true,
        beforeSend: (@Sendable () throws -> Void)? = nil,
        retryAfterRateLimit: (Request) throws -> Request,
        refreshAfterUnauthorized: (Request) async throws -> Request?
    ) async throws -> Response {
        var attempt = initial
        var canRetryUnauthorized = retryOn401
        var canRetryRateLimit = retryOn429
        while true {
            let result = try await send(
                attempt.request, urlSession: urlSession, governor: governor,
                label: label, repeatsUnstartedWrites: repeatsUnstartedWrites, beforeSend: beforeSend)
            if result.response.statusCode == 429, canRetryRateLimit {
                canRetryRateLimit = false
                attempt = try retryAfterRateLimit(attempt)
                continue
            }
            if result.response.statusCode == 401, canRetryUnauthorized,
                let retry = try await refreshAfterUnauthorized(attempt)
            {
                canRetryUnauthorized = false
                attempt = retry
                continue
            }
            return result
        }
    }

    /// Sends the request again after a short loss of the network: a read always, a write only when it never started.
    /// A write that can have reached Proton keeps its error, and the caller finds out what happened.
    private static func send(
        _ request: URLRequest,
        urlSession: URLSession,
        governor: ProtonRequestGovernor,
        label: ProtonRequestLabel,
        repeatsUnstartedWrites: Bool, beforeSend: (@Sendable () throws -> Void)?
    ) async throws -> Response {
        var start = RequestStartRecorder()
        let attempt = {
            start = RequestStartRecorder()
            do {
                return try await sendOnce(
                    request, urlSession: urlSession, governor: governor, label: label, taskDelegate: start,
                    beforeSend: beforeSend)
            } catch  where beforeSend != nil && !repeatsUnstartedWrites && start.provesNoStart(error) {
                throw ConnectionLossWait.WriteFailure.neverStarted(error)
            }
        }
        return try await governor.connectionLoss.run(attempt) { error in
            label.isRead || (repeatsUnstartedWrites && start.provesNoStart(error))
        }
    }

    /// Each attempt releases its own permit before any retry policy or refresh callback runs.
    private static func sendOnce(
        _ request: URLRequest,
        urlSession: URLSession,
        governor: ProtonRequestGovernor,
        label: ProtonRequestLabel,
        taskDelegate: any URLSessionTaskDelegate, beforeSend: (@Sendable () throws -> Void)?
    ) async throws -> Response {
        let permit = try await governor.acquire(
            scope: .api, priority: ProtonRequestContext.fixedAPIPriority, label: label)
        let data: Data
        let response: URLResponse
        do {
            try beforeSend?()
            (data, response) = try await urlSession.data(for: request, delegate: taskDelegate)
        } catch {
            await governor.finish(
                permit, statusCode: nil, cancelled: FailureCancellation.isCancellation(error))
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            await governor.finish(permit, statusCode: nil)
            throw Failure.invalidResponse
        }
        await governor.finish(
            permit, statusCode: http.statusCode, retryAfter: ProtonRetryAfter.seconds(from: http))
        return Response(data: data, response: http)
    }
}

/// Refuses redirects and records whether the request started to leave the device.
private final class RequestStartRecorder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var started: Bool?

    /// False without metrics: only a proof allows a second write.
    func provesNoStart(_ error: any Error) -> Bool {
        // A lost connection existed, so the write can have left on it.
        guard lock.withLock({ started == false }), let failure = error as? URLError else { return false }
        switch failure.code {
        case .networkConnectionLost: return false
        case .dataNotAllowed, .internationalRoamingOff: return true
        default: return ConnectionLossWait.isConnectionFailure(error)
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let starts = metrics.transactionMetrics.map(\.requestStartDate)
        lock.withLock { started = starts.isEmpty ? nil : starts.contains { $0 != nil } }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        await RedirectRefusingTaskDelegate.shared.urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: request)
    }
}
