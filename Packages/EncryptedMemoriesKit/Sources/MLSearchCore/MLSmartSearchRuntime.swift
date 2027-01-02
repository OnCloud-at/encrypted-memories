import Foundation
import PhotosCore

/// One atomic view of the host's library identities.
///
/// `isAuthoritative` distinguishes a genuinely empty library from the transient empty state while
/// a persisted/server timeline is still hydrating. Destructive index reconciliation may only use
/// authoritative snapshots.
public struct MLAssetInventorySnapshot: Sendable, Equatable {
    public let uids: [PhotoUID]
    /// The photos in which faces are looked for: `uids` without those outside the main view.
    public var uidsForFaces: [PhotoUID] {
        guard isAuthoritativeForFaces else { return [] }
        return uidsWithoutFaces.isEmpty ? uids : filterFaceUIDs { _ in true }
    }
    private let uidsWithoutFaces: Set<PhotoUID>
    /// Whether `uidsForFaces` is complete, so a photo that it does not list has left the library.
    public let isAuthoritativeForFaces: Bool
    public let isAuthoritative: Bool
    public let sourceEpoch: LibrarySourceEpoch?
    public let sourceRevision: UInt64?

    public init(
        uids: [PhotoUID],
        uidsWithoutFaces: Set<PhotoUID> = [],
        isAuthoritative: Bool,
        isAuthoritativeForFaces: Bool? = nil,
        sourceEpoch: LibrarySourceEpoch? = nil,
        sourceRevision: UInt64? = nil
    ) {
        self.uids = uids
        self.uidsWithoutFaces = uidsWithoutFaces
        self.isAuthoritative = isAuthoritative
        self.isAuthoritativeForFaces = isAuthoritativeForFaces ?? isAuthoritative
        self.sourceEpoch = sourceEpoch
        self.sourceRevision = sourceRevision
    }

    /// A later state of the same library source. The callers check the authority that they need.
    func follows(_ previous: MLAssetInventorySnapshot) -> Bool {
        guard previous.sourceEpoch == sourceEpoch else { return false }
        switch (previous.sourceRevision, sourceRevision) {
        case (.none, .none): return true
        case (.some(let previous), .some(let current)): return current >= previous
        default: return false
        }
    }

    public static let hydrating = MLAssetInventorySnapshot(uids: [], isAuthoritative: false)

    public static func authoritative(_ uids: [PhotoUID]) -> MLAssetInventorySnapshot {
        MLAssetInventorySnapshot(uids: uids, isAuthoritative: true)
    }

    func faceUIDs(matching matches: Set<PhotoUID>) -> [PhotoUID] {
        guard isAuthoritativeForFaces, !matches.isEmpty else { return [] }
        return filterFaceUIDs(matches.contains)
    }

    private func filterFaceUIDs(_ matches: (PhotoUID) -> Bool) -> [PhotoUID] {
        uids.filter { matches($0) && !uidsWithoutFaces.contains($0) }
    }

    /// Keep query membership scratch space proportional to the number of candidates.
    func missingUIDs(in candidates: some Sequence<PhotoUID>) -> Set<PhotoUID> {
        var missing = Set(candidates)
        guard !missing.isEmpty else { return missing }
        for uid in uids {
            missing.remove(uid)
            if missing.isEmpty { break }
        }
        return missing
    }

    /// Adapts the universal source scope without losing deterministic timeline order or authority.
    public init(analysisScope scope: AnalysisDerivedDataScope) {
        self.init(
            uids: scope.orderedUIDs,
            uidsWithoutFaces: scope.uidsOutsideMainProjection,
            isAuthoritative: scope.isAuthoritative,
            isAuthoritativeForFaces: scope.isMainProjectionAuthoritative,
            sourceEpoch: scope.epoch,
            sourceRevision: scope.revision
        )
    }
}

/// Current library identities, published by a host when its complete timeline changes.
/// Index retries read the copy-on-write snapshot without hopping to a UI actor.
public final class MLAssetUniverse: @unchecked Sendable {
    private let lock = NSLock()
    private var inventory: MLAssetInventorySnapshot
    private var acceptsSourceScopes = true

    public init() {
        inventory = .hydrating
    }

    public init(authoritative uids: [PhotoUID]) {
        inventory = .authoritative(uids)
    }

    public init(analysisScope scope: AnalysisDerivedDataScope) {
        inventory = MLAssetInventorySnapshot(analysisScope: scope)
    }

    /// Marks a new host/session hydration boundary. This never publishes an authoritative empty
    /// library and therefore cannot trigger destructive reconciliation.
    public func beginHydration() {
        lock.withLock {
            // A source-bound universe must be replaced for a new graph epoch. The legacy API cannot erase
            // its epoch/revision fence and let an old scope become current again.
            guard inventory.sourceEpoch == nil else { return }
            inventory = .hydrating
        }
    }

    /// Starts a replacement graph session on a long-lived host universe. The empty inventory is explicitly
    /// non-authoritative, and old-epoch publishers cannot populate it afterwards.
    public func resetSourceSession(to epoch: LibrarySourceEpoch) {
        lock.withLock {
            acceptsSourceScopes = true
            inventory = MLAssetInventorySnapshot(
                uids: [],
                isAuthoritative: false,
                sourceEpoch: epoch,
                sourceRevision: nil
            )
        }
    }

    /// Closes the current graph admission before an account or backend replacement begins.
    /// Old asynchronous publishers remain rejected until the next graph explicitly resets the session.
    public func invalidateSourceSession() {
        lock.withLock {
            acceptsSourceScopes = false
            inventory = .hydrating
        }
    }

    /// Publishes one complete inventory. Repeating the same snapshot is a no-op so duplicate host
    /// notifications cannot create another indexing generation.
    @discardableResult
    public func publishAuthoritative(_ uids: [PhotoUID]) -> Bool {
        lock.withLock {
            guard acceptsSourceScopes, inventory.sourceEpoch == nil else { return false }
            let next = MLAssetInventorySnapshot.authoritative(uids)
            guard inventory != next else { return false }
            inventory = next
            return true
        }
    }

    /// Publishes the exact currently accessible source inventory.
    ///
    /// Authority controls destructive index reconciliation. It does not extend query visibility: an
    /// explicitly removed source disappears immediately even while a different source is refreshing.
    @discardableResult
    public func publish(_ scope: AnalysisDerivedDataScope) -> Bool {
        lock.withLock {
            guard acceptsSourceScopes else { return false }
            if let sourceEpoch = inventory.sourceEpoch {
                guard sourceEpoch == scope.epoch else { return false }
                if let sourceRevision = inventory.sourceRevision {
                    guard scope.revision > sourceRevision else { return false }
                }
            }
            let next = MLAssetInventorySnapshot(analysisScope: scope)
            guard inventory != next else { return false }
            inventory = next
            return true
        }
    }

    public func snapshot() -> MLAssetInventorySnapshot {
        lock.withLock { inventory }
    }
}

/// One live inference+index session bound to exactly one installed model epoch.
///
/// `MLSearchService` is the canonical implementation; tests inject fakes. A session owns its
/// model residency: `shutdown()` must release every model and cached vector block so a switch
/// or purge can never leak the previous epoch's memory.
public protocol MLSmartSearchSession: Sendable {
    var descriptor: MLModelDescriptor { get }
    func indexQuantum(
        _ assets: [PhotoUID],
        libraryGeneration: UInt64,
        maximumAssets: Int,
        shouldContinue: @escaping @Sendable () -> Bool,
        observer: MLIndexPassObserver
    ) async -> MLIndexPassOutcome
    /// Assets of `assets` with a permanent failure and no embedding. The lifecycle skips this query after a pass
    /// whose `progress.permanentFailure` is zero, so a session must include every such asset, also from earlier
    /// passes and earlier runs, in `progress.permanentFailure`.
    func permanentlyUnavailableAssetUIDs(_ assets: [PhotoUID]) async throws -> Set<PhotoUID>
    func search(_ text: String, limit: Int) async throws -> MLSearchResults
    func search(
        _ text: String, limit: Int, shouldContinue: @escaping @Sendable () -> Bool
    ) async throws -> MLSearchResults
    func searchBatch(
        _ texts: [String], limit: Int, shouldContinue: @escaping @Sendable () -> Bool
    ) async throws -> MLSearchBatchResults
    /// The photos most similar to `uid` that `isEligible` accepts, best first.
    func similarPhotoUIDs(
        to uid: PhotoUID, limit: Int, isEligible: @escaping @Sendable (PhotoUID) -> Bool,
        shouldContinue: @escaping @Sendable () -> Bool
    ) async throws -> [PhotoUID]
    func releaseMemory() async
    func shutdown() async
}

public extension MLSmartSearchSession {
    func searchBatch(
        _ texts: [String], limit: Int, shouldContinue: @escaping @Sendable () -> Bool
    ) async throws -> MLSearchBatchResults {
        var results: [MLSearchResults] = []
        for text in texts {
            results.append(try await search(text, limit: limit, shouldContinue: shouldContinue))
        }
        // A fallback session cannot establish shared scan membership. Fail closed for previews.
        return MLSearchBatchResults(results: results, scannedUIDs: [])
    }

    func search(
        _ text: String, limit: Int, shouldContinue: @escaping @Sendable () -> Bool
    ) async throws -> MLSearchResults {
        try Task.checkCancellation()
        guard shouldContinue() else { throw CancellationError() }
        let results = try await search(text, limit: limit)
        try Task.checkCancellation()
        guard shouldContinue() else { throw CancellationError() }
        return results
    }

    func permanentlyUnavailableAssetUIDs(_ assets: [PhotoUID]) async -> Set<PhotoUID> { [] }

    func similarPhotoUIDs(
        to uid: PhotoUID, limit: Int, isEligible: @escaping @Sendable (PhotoUID) -> Bool,
        shouldContinue: @escaping @Sendable () -> Bool
    ) async throws -> [PhotoUID] { throw MLSmartSearchQueryError.unavailable }
}

/// Builds a runtime session for a verified installation. The Apple adapter compiles/loads the
/// CoreML package here (ANE-first compute policy); Core never sees CoreML.
public protocol MLSmartSearchRuntimeProvider: Sendable {
    /// May perform expensive one-time preparation (model compilation). Must throw rather than
    /// return a session whose encoder does not match `model.entry.descriptor`.
    ///
    /// - Parameters:
    ///   - shouldContinueIndexing: consulted at asset boundaries; indexing passes stop promptly
    ///     (after the current durable chunk) when it returns `false`.
    func makeSession(
        model: MLInstalledModel,
        store: any MLIndexStore,
        shouldContinueIndexing: @escaping @Sendable () -> Bool
    ) async throws -> any MLSmartSearchSession
}

/// Owns the persistent index store handle so the lifecycle can close it before purging files.
public protocol MLIndexStoreProvider: Sendable {
    /// Open (or return the already-open) store. Idempotent.
    func openStore() -> (any MLIndexStore)?
    /// Close the underlying handle so database files can be deleted safely.
    func closeStore()
}

/// Host-injected scheduling gate for background indexing. Capability-based: the platform maps
/// thermal state, low power, visible thumbnail demand and lifecycle phase into one answer.
public protocol MLIndexingGovernor: Sendable {
    func permitsIndexing() -> Bool
    /// The runtime whose preparation budget is already checked by the live indexing gate.
    var preparationRuntime: LibraryRuntimeState? { get }
}

extension MLIndexingGovernor {
    public var preparationRuntime: LibraryRuntimeState? { nil }

    func permitsPreparation(in runtime: LibraryRuntimeState) -> Bool {
        permitsIndexing() && (preparationRuntime === runtime || runtime.snapshot().permitsAutomaticModelPreparation)
    }
}

/// Trivially permissive governor for tests and previews.
public struct MLAlwaysPermitsIndexing: MLIndexingGovernor {
    public init() {}
    public func permitsIndexing() -> Bool { true }
}

// Search and indexing are satisfied by MLSearchService's existing API; only shutdown is new.
extension MLSearchService: MLSmartSearchSession {
    public func shutdown() async {
        await releaseMemory()
    }
}

/// Lazily opened, closable handle around the persistent SQLite index store.
public final class SQLiteMLIndexStoreProvider: MLIndexStoreProvider, @unchecked Sendable {
    private let url: URL
    private let policy: LibraryDatabasePolicy
    private let cipher: any MLVectorCipher
    private let lock = NSLock()
    private var store: SQLiteMLIndexStore?

    public init(url: URL, policy: LibraryDatabasePolicy = .conservative, cipher: any MLVectorCipher) {
        self.url = url
        self.policy = policy
        self.cipher = cipher
    }

    public func openStore() -> (any MLIndexStore)? {
        lock.withLock {
            if let store { return store }
            let opened = SQLiteMLIndexStore(url: url, policy: policy, cipher: cipher)
            store = opened
            return opened
        }
    }

    public func closeStore() {
        lock.withLock {
            store?.close()
            store = nil
        }
    }
}
