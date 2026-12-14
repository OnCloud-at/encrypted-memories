import Foundation
import ProtonDriveSDK

@testable import ProtonDriveBackend

/// What the duplicate service asked the SDK for, one entry per `findPhotoDuplicates` call.
final class PhotoDuplicatesCallLog: @unchecked Sendable {
    struct Call: Sendable {
        let queries: [PhotoDuplicateQuery]
        let matchTypes: Set<PhotoDuplicateMatchType>
        /// What the SHA-1 provider of the call answers for the first query, when the fake asked it.
        let sha1: Data?
    }

    private let lock = NSLock()
    private var recorded: [Call] = []

    func record(_ call: Call) { lock.withLock { recorded.append(call) } }
    var calls: [Call] { lock.withLock { recorded } }
}

/// The SDK's batch duplicate lookup with scripted answers. Without a script, each query is no duplicate.
struct ScriptedPhotoDuplicatesClient: SDKPhotoDuplicatesClient {
    /// The call throws this error instead of answering.
    var failure: (any Error)?
    /// The answer to each query, by query ID. A query without an answer gets no result at all.
    var status: @Sendable (String) -> PhotoDuplicateResult.Status? = { _ in .notDuplicate }
    let log = PhotoDuplicatesCallLog()

    /// The results that the call streams, in this order, whatever the queries are. A script of this kind can answer
    /// for a query that was not asked and answer one query twice.
    var results: [PhotoDuplicateResult]?

    init(failure: (any Error)? = nil) { self.failure = failure }

    init(results: [PhotoDuplicateResult]) { self.results = results }

    init(status: @escaping @Sendable (String) -> PhotoDuplicateResult.Status?) { self.status = status }

    /// Every query gets the same answer.
    init(answering fixed: PhotoDuplicateResult.Status) { self.status = { _ in fixed } }

    func findPhotoDuplicates(
        queries: [PhotoDuplicateQuery],
        matchTypes: Set<PhotoDuplicateMatchType>,
        sha1Provider: @escaping PhotoDuplicateSha1Provider,
        cancellationToken: UUID,
        onResult: @escaping PhotoDuplicateResultCallback
    ) async throws {
        let sha1 = try await queries.first.asyncMap { try await sha1Provider($0.queryId) }
        log.record(.init(queries: queries, matchTypes: matchTypes, sha1: sha1))
        if let failure { throw failure }
        if let results {
            results.forEach(onResult)
            return
        }
        for query in queries {
            if let answer = status(query.queryId) { onResult(.init(queryId: query.queryId, status: answer)) }
        }
    }

    func cancelFindPhotoDuplicates(cancellationToken: UUID) async throws {}
}

extension Optional {
    fileprivate func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }
        return try await transform(self)
    }
}
