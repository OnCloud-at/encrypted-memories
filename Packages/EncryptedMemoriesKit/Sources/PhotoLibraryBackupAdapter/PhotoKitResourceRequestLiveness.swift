import Foundation

/// Bridges one callback-driven PhotoKit resource request into Swift concurrency without allowing
/// a missing completion callback to retain the shared heavy-work permit forever.
///
/// Data callbacks run under the same lock as terminal resolution. A timeout therefore waits for an
/// in-progress chunk to finish, cancels the native request, and only then resumes the continuation;
/// cleanup can never race a late writer or SHA accumulator update. Only real progress resets the monotonic
/// deadlines: a received chunk, or a progress fraction above the highest one since the transfer (re)started. A
/// repeated fraction is not progress, so zero-progress callbacks cannot keep a request alive; a lower fraction
/// means Photos started the transfer again, and the fractions after it count from there. Large resources may run
/// indefinitely while they move. The inactivity deadline (`stallTimeout`) applies to every request; the shorter
/// optional no-progress deadline (`noProgressTimeout`) ends a request with network access that does not move, for
/// example one that Photos keeps in its availability ("make available") change, with its own error (#1674). The
/// resolver sets it for every request with network access, also a copy for upload of an original on the device.
final class PhotoKitResourceRequestLivenessGuard<RequestID: Sendable>: @unchecked Sendable {
    static var defaultStallTimeout: TimeInterval { 180 }
    static var defaultPollInterval: TimeInterval { 5 }

    private struct FinishAction {
        let continuation: CheckedContinuation<Void, Error>?
        let result: Result<Void, Error>
        let requestIDToCancel: RequestID?
        let watchdog: Task<Void, Never>?
    }

    private let lock = NSLock()
    private let stallTimeout: TimeInterval
    private let pollInterval: TimeInterval
    private let noProgressTimeout: TimeInterval?
    private let automaticallyStartsWatchdog: Bool
    private let now: @Sendable () -> TimeInterval
    private let timeoutError: @Sendable () -> Error
    private let noProgressError: @Sendable () -> Error
    private let requestAdmission: @Sendable () throws -> Void
    private let cancelRequest: @Sendable (RequestID) -> Void

    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?
    private var requestID: RequestID?
    private var cancelWhenRegistered = false
    /// The last real progress: the start of the request, a received chunk, or a higher fraction.
    private var lastProgress: TimeInterval
    /// The highest progress fraction since the transfer (re)started. It starts at 0, so a callback that reports 0
    /// is never progress.
    private var highestFraction = 0.0
    private var watchdogTask: Task<Void, Never>?

    init(
        stallTimeout: TimeInterval = PhotoKitResourceRequestLivenessGuard.defaultStallTimeout,
        pollInterval: TimeInterval = PhotoKitResourceRequestLivenessGuard.defaultPollInterval,
        noProgressTimeout: TimeInterval? = nil,
        automaticallyStartsWatchdog: Bool = true,
        requestAdmission: @Sendable @escaping () throws -> Void = {},
        now: @Sendable @escaping () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        },
        timeoutError: @Sendable @escaping () -> Error = {
            URLError(.timedOut)
        },
        noProgressError: @Sendable @escaping () -> Error = {
            URLError(.timedOut)
        },
        cancelRequest: @Sendable @escaping (RequestID) -> Void
    ) {
        self.stallTimeout = max(0.01, stallTimeout)
        self.pollInterval = max(0.01, min(pollInterval, stallTimeout))
        self.noProgressTimeout = noProgressTimeout.map { max(0.01, $0) }
        self.automaticallyStartsWatchdog = automaticallyStartsWatchdog
        self.requestAdmission = requestAdmission
        self.now = now
        self.timeoutError = timeoutError
        self.noProgressError = noProgressError
        self.cancelRequest = cancelRequest
        lastProgress = now()
    }

    deinit {
        watchdogTask?.cancel()
    }

    func waitForCompletion(starting request: () -> RequestID) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                guard install(continuation) else { return }
                do {
                    try requestAdmission()
                    register(request())
                } catch {
                    complete(error: error)
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            self.cancel()
        }
    }

    /// Serializes received-data mutation against terminal timeout/cancellation. Once terminal, late
    /// callbacks are ignored and cannot touch a finalized digest or discarded partial file.
    func receiveData(_ operation: () throws -> Void) {
        var action: FinishAction?
        lock.lock()
        if result == nil {
            do {
                try operation()
                lastProgress = now()
            } catch {
                action = finishLocked(.failure(error), cancelUnderlyingRequest: true)
            }
        }
        lock.unlock()
        perform(action)
    }

    /// A PhotoKit progress callback. Only a fraction above the highest one since the transfer (re)started is
    /// progress. A lower fraction restarts the count without being progress itself, so a transfer that Photos
    /// starts again from 0 counts as moving once it rises again. A value outside 0...1 (also NaN or infinity) is
    /// ignored: it is no progress and never becomes the maximum, which would switch the bound off.
    func markProgress(_ fraction: Double) {
        lock.withLock {
            guard result == nil, (0...1).contains(fraction) else { return }
            if fraction > highestFraction {
                highestFraction = fraction
                lastProgress = now()
            } else if fraction < highestFraction {
                highestFraction = fraction
            }
        }
    }

    func complete(error: Error?) {
        finish(error.map(Result.failure) ?? .success(()), cancelUnderlyingRequest: false)
    }

    func cancel() {
        finish(.failure(CancellationError()), cancelUnderlyingRequest: true)
    }

    /// Internal deterministic seam: production calls this from the monotonic watchdog; tests drive
    /// it with a manual clock so liveness coverage does not depend on wall-clock sleeps.
    @discardableResult
    func checkForStall() -> Bool {
        let action: FinishAction? = lock.withLock {
            guard result == nil else { return nil }
            let idle = max(0, now() - lastProgress)
            if let noProgressTimeout, idle >= noProgressTimeout {
                return finishLocked(.failure(noProgressError()), cancelUnderlyingRequest: true)
            }
            guard idle >= stallTimeout else { return nil }
            return finishLocked(.failure(timeoutError()), cancelUnderlyingRequest: true)
        }
        perform(action)
        return action != nil
    }

    var hasRegisteredRequest: Bool {
        lock.withLock { requestID != nil }
    }

    private func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        let immediate: Result<Void, Error>? = lock.withLock {
            if let result { return result }
            self.continuation = continuation
            lastProgress = now()
            return nil
        }
        if let immediate {
            continuation.resume(with: immediate)
            return false
        }
        startWatchdogIfNeeded()
        return true
    }

    private func register(_ requestID: RequestID) {
        let cancelImmediately: Bool = lock.withLock {
            guard result == nil else { return cancelWhenRegistered }
            self.requestID = requestID
            return false
        }
        if cancelImmediately { cancelRequest(requestID) }
    }

    private func startWatchdogIfNeeded() {
        guard automaticallyStartsWatchdog else { return }
        lock.withLock {
            guard result == nil, watchdogTask == nil else { return }
            watchdogTask = Task.detached(priority: .utility) { [weak self] in
                await self?.watchForStall()
            }
        }
    }

    private func watchForStall() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(pollInterval * 1_000_000_000)
                )
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            if checkForStall() { return }
            if lock.withLock({ result != nil }) { return }
        }
    }

    private func finish(
        _ result: Result<Void, Error>,
        cancelUnderlyingRequest: Bool
    ) {
        let action = lock.withLock {
            finishLocked(result, cancelUnderlyingRequest: cancelUnderlyingRequest)
        }
        perform(action)
    }

    private func finishLocked(
        _ result: Result<Void, Error>,
        cancelUnderlyingRequest: Bool
    ) -> FinishAction? {
        guard self.result == nil else { return nil }
        self.result = result
        cancelWhenRegistered = cancelUnderlyingRequest
        let action = FinishAction(
            continuation: continuation,
            result: result,
            requestIDToCancel: cancelUnderlyingRequest ? requestID : nil,
            watchdog: watchdogTask
        )
        continuation = nil
        watchdogTask = nil
        return action
    }

    private func perform(_ action: FinishAction?) {
        guard let action else { return }
        action.watchdog?.cancel()
        if let requestID = action.requestIDToCancel {
            cancelRequest(requestID)
        }
        action.continuation?.resume(with: action.result)
    }
}
