import CoreGraphics
import Foundation
import ImageIO
import PhotosCore
import Testing

@testable import MLSearchAppleAdapter

struct FileImageSource: CoreMLImageSource {
    let urlsByUID: [PhotoUID: URL]

    func image(for uid: PhotoUID) async -> CoreMLImageSourceOutcome {
        guard let url = urlsByUID[uid],
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return .permanentFailure(reason: "unreadable reference image") }
        return .image(CoreMLSourceImage(cgImage: image))
    }
}

struct EmptyImageSource: CoreMLImageSource {
    func image(for uid: PhotoUID) async -> CoreMLImageSourceOutcome { .transientFailure }
}

/// Each subclass has its own responses and request history, even when suites run concurrently.
class CatalogStubProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var responses: [URL: Data] = [:]
        /// URLs that answer with a 302 redirect to the mapped URL instead of their response.
        var redirects: [URL: URL] = [:]
        /// Extra header fields of every answer. A request with the same `ETag` gets a 304.
        var headers: [String: String] = [:]
        var requests: [URLRequest] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [ObjectIdentifier: State] = [:]
    private var finishRedirectedLoad: Task<Void, Never>?

    /// Hands the protocol instance to the task that finishes a refused redirect, without holding it strongly.
    private final class LoadingProtocol: @unchecked Sendable {
        weak var owner: URLProtocol?
        init(_ owner: URLProtocol) { self.owner = owner }
    }

    class func configure(responses: [URL: Data], redirects: [URL: URL] = [:], headers: [String: String] = [:]) {
        CatalogStubProtocol.lock.withLock {
            CatalogStubProtocol.states[ObjectIdentifier(self)] = State(
                responses: responses, redirects: redirects, headers: headers)
        }
    }

    class func replaceResponse(_ data: Data, for url: URL) {
        CatalogStubProtocol.lock.withLock {
            CatalogStubProtocol.states[ObjectIdentifier(self), default: State()].responses[url] = data
        }
    }

    class var recordedRequests: [URLRequest] {
        CatalogStubProtocol.lock.withLock { CatalogStubProtocol.states[ObjectIdentifier(self)]?.requests ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (data, redirectTarget, headers) = CatalogStubProtocol.lock.withLock {
            () -> (Data?, URL?, [String: String]) in
            let key = ObjectIdentifier(type(of: self))
            CatalogStubProtocol.states[key, default: State()].requests.append(request)
            guard let url = request.url, let state = CatalogStubProtocol.states[key] else { return (nil, nil, [:]) }
            return (state.responses[url], state.redirects[url], state.headers)
        }
        if let redirectTarget, let url = request.url {
            let redirect = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": redirectTarget.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectTarget), redirectResponse: redirect)
            // The task delegate decides after this call. A refused redirect leaves this load to answer with the
            // redirect itself, as a real HTTP stack does; a followed one stops it first, which cancels the answer.
            let loading = LoadingProtocol(self)
            finishRedirectedLoad = Task { [loading] in
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let owner = loading.owner else { return }
                owner.client?.urlProtocol(owner, didReceive: redirect, cacheStoragePolicy: .notAllowed)
                owner.client?.urlProtocolDidFinishLoading(owner)
            }
            return
        }
        guard let data, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let etag = request.value(forHTTPHeaderField: "If-None-Match")
        let isUnchanged = etag != nil && etag == headers["ETag"]
        let response = HTTPURLResponse(
            url: url, statusCode: isUnchanged ? 304 : 200, httpVersion: nil,
            headerFields: headers.merging(["Content-Length": String(isUnchanged ? 0 : data.count)]) { $1 })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !isUnchanged { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { finishRedirectedLoad?.cancel() }
}

func catalogStubSession(for protocolClass: CatalogStubProtocol.Type) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [protocolClass]
    return URLSession(configuration: configuration)
}

@Suite(.serialized) struct CatalogStubProtocolIsolationTests {
    private final class First: CatalogStubProtocol, @unchecked Sendable {}
    private final class Second: CatalogStubProtocol, @unchecked Sendable {}

    @Test func independentSuitesCanUseTheSameURL() async throws {
        let url = URL(string: "https://catalog-fixture.test/data")!
        First.configure(responses: [url: Data("first".utf8)])
        Second.configure(responses: [url: Data("second".utf8)])
        let firstSession = catalogStubSession(for: First.self)
        let secondSession = catalogStubSession(for: Second.self)
        defer {
            firstSession.invalidateAndCancel()
            secondSession.invalidateAndCancel()
        }
        async let first = firstSession.data(from: url)
        async let second = secondSession.data(from: url)
        let (a, b) = try await (first, second)
        #expect(a.0 == Data("first".utf8))
        #expect(b.0 == Data("second".utf8))
        #expect(First.recordedRequests.map(\.url) == [url])
        #expect(Second.recordedRequests.map(\.url) == [url])
    }
}
