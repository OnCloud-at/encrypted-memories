import Foundation
import SQLiteTestSupport

/// Holds the answer of the requests that `hold(whenRequest:)` matches until `release(status:body:)`, so a test can
/// run other work while one request of the code under test is still on its way. Every other request falls through to
/// the next protocol of the session, usually `StubURLProtocol`. The state is static because URLSession creates the
/// protocol itself; suites that use it are nested in `DriveSessionStubSuite`, which runs serialized. It holds one
/// request at a time: a second matching request while one is held is not supported.
final class HeldRequestGate: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var matcher: (@Sendable (URLRequest) -> Bool)?
    nonisolated(unsafe) private static var holding: HeldRequestGate?
    nonisolated(unsafe) private static var holdSignal = AsyncTestSignal()

    static var isHolding: Bool { lock.withLock { holding != nil } }

    /// Waits for the current or next held request. The limit only ends a hung test.
    static func waitForHold(limit: Duration = AsyncTestSignal.hangLimit) async -> Bool {
        let (signal, isHolding) = lock.withLock { (holdSignal, holding != nil) }
        if isHolding { return true }
        return await signal.wait(limit: limit)
    }

    static func waitForHoldSignal(until producerFinished: AsyncTestSignal) async -> Bool {
        let signal = lock.withLock { holdSignal }
        return await signal.wait(until: producerFinished)
    }

    /// Releases nothing; a held request ends when its task is cancelled.
    static func reset() {
        lock.withLock {
            matcher = nil
            holding = nil
            holdSignal = AsyncTestSignal()
        }
    }

    /// Holds every later request for which `matches` is true. The match stays until `reset()`.
    static func hold(whenRequest matches: @escaping @Sendable (URLRequest) -> Bool) {
        lock.withLock { matcher = matches }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        lock.withLock { matcher }?(request) == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let signal = Self.lock.withLock { () -> AsyncTestSignal in
            Self.holding = self
            return Self.holdSignal
        }
        signal.fire()
    }
    override func stopLoading() {
        Self.lock.withLock {
            guard Self.holding === self else { return }
            Self.holding = nil
            Self.holdSignal = AsyncTestSignal()
        }
    }

    /// Answers the held request with `status` and `body`. Later matching requests are held again.
    static func release(status: Int = 200, body: String) {
        let pending = lock.withLock { () -> HeldRequestGate? in
            defer {
                if holding != nil {
                    holding = nil
                    holdSignal = AsyncTestSignal()
                }
            }
            return holding
        }
        guard let pending, let url = pending.request.url else { return }
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        pending.client?.urlProtocol(pending, didReceive: response, cacheStoragePolicy: .notAllowed)
        pending.client?.urlProtocol(pending, didLoad: Data(body.utf8))
        pending.client?.urlProtocolDidFinishLoading(pending)
    }
}

extension AsyncTestSignal {
    /// Waits for the event also after the awaiting task was cancelled.
    func waitIgnoringCancellation() async {
        _ = await Task.detached { await self.wait(limit: AsyncTestSignal.hangLimit) }.value
    }
}
