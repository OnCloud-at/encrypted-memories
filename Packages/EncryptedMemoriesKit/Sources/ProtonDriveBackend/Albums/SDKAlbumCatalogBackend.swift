import AlbumCore
import Foundation
import PhotosCore
import ProtonDriveSDK
import UploadCore

/// Narrow testable surface over the SDK actor. Keeping the protocol here avoids leaking SDK types
/// into AlbumCore while allowing catalog/cancellation/partial-result behavior to be tested without
/// constructing a signed-in Proton client.
protocol SDKPhotoCatalogClient: AnyObject, Sendable {
    func enumerateAlbumNodeUids(
        cancellationToken: UUID,
        onNodeUidEnumerated: @escaping NodeUidCallback
    ) async throws
    func cancelEnumerateAlbumNodeUids(cancellationToken: UUID) async throws
    func enumerateSharedWithMeNodeUids(
        cancellationToken: UUID,
        onNodeUidEnumerated: @escaping NodeUidCallback
    ) async throws
    func cancelEnumerateSharedWithMeNodeUids(cancellationToken: UUID) async throws
    func enumerateAlbum(
        albumUid: SDKNodeUid,
        cancellationToken: UUID,
        onAlbumItemEnumerated: @escaping AlbumItemCallback
    ) async throws
    func cancelEnumerateAlbum(cancellationToken: UUID) async throws
    func getNode(nodeUid: SDKNodeUid, cancellationToken: UUID) async throws -> DriveNode?
    func cancelGetNode(cancellationToken: UUID) async throws
    func enumerateNodes(
        nodeUids: [SDKNodeUid],
        cancellationToken: UUID,
        onNodeEnumerated: @escaping NodeCallback
    ) async throws
    func cancelEnumerateNodes(cancellationToken: UUID) async throws
    func leaveSharedNode(nodeUid: SDKNodeUid, cancellationToken: UUID) async throws
    func cancelLeaveSharedNode(cancellationToken: UUID) async throws
}

extension EncryptedMemoriesClient: SDKPhotoCatalogClient {}

enum SDKAlbumCatalogError: LocalizedError {
    case missingNode(AlbumNodeIdentifier)
    case invalidNodeBatch
    case unexpectedOwnedNode(AlbumNodeIdentifier)
    case unexpectedSharedNode(AlbumNodeIdentifier)
    case unexpectedPhotoNode(AlbumNodeIdentifier)
    case invalidCaptureTime(AlbumNodeIdentifier)

    var errorDescription: String? {
        switch self {
        case .missingNode(let node):
            "SDK returned no node for \(node.volumeID)~\(node.nodeID)"
        case .invalidNodeBatch:
            "SDK returned a repeated or unrequested node ID"
        case .unexpectedOwnedNode(let node):
            "SDK album catalog returned a non-album node for \(node.volumeID)~\(node.nodeID)"
        case .unexpectedSharedNode(let node):
            "SDK shared photo catalog returned an unsupported node for \(node.volumeID)~\(node.nodeID)"
        case .unexpectedPhotoNode(let node):
            "SDK membership lookup returned a non-photo node for \(node.volumeID)~\(node.nodeID)"
        case .invalidCaptureTime(let node):
            "SDK album content returned an invalid capture time for \(node.volumeID)~\(node.nodeID)"
        }
    }
}

/// One account-scoped, short-lived snapshot shared by album UI and derived-data source discovery.
/// Concurrent callers join one SDK enumeration instead of repeating every bounded `getNode` request.
actor SDKSharedAlbumSnapshotCache {
    private struct CachedSnapshot {
        let nodes: [AlbumNode]
        let expiresAt: ContinuousClock.Instant
    }

    private struct Flight {
        let id: UUID
        let generation: UInt64
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<[AlbumNode], any Error>]
    }

    private struct ScopeState {
        var generation: UInt64 = 0
        var cached: CachedSnapshot?
        var flight: Flight?
    }

    private struct OrphanedFlight {
        let scope: ObjectIdentifier
        let task: Task<Void, Never>
    }

    private let lifetime: Duration
    private var scopes: [ObjectIdentifier: ScopeState] = [:]
    private var orphanedFlights: [UUID: OrphanedFlight] = [:]

    init(lifetime: Duration = .seconds(5)) {
        self.lifetime = lifetime
    }

    func value(
        client: any SDKPhotoCatalogClient,
        loader: @escaping @Sendable () async throws -> [AlbumNode]
    ) async throws -> [AlbumNode] {
        try Task.checkCancellation()
        let scope = ObjectIdentifier(client)
        let now = ContinuousClock.now
        if let cached = scopes[scope]?.cached, now < cached.expiresAt {
            try Task.checkCancellation()
            return cached.nodes
        }
        let waiterID = UUID()
        let nodes = try await withTaskCancellationHandler {
            try await wait(
                scope: scope,
                waiterID: waiterID,
                loader: loader
            )
        } onCancel: {
            Task { await self.cancelWaiter(scope: scope, waiterID: waiterID) }
        }
        try Task.checkCancellation()
        return nodes
    }

    /// Fences one account immediately. Canceled native work remains tracked for the shutdown join,
    /// so a successful leave never waits on a non-cooperative SDK cancellation callback.
    func invalidate(client: any SDKPhotoCatalogClient) {
        fence(scopes: [ObjectIdentifier(client)])
    }

    func invalidateAll() async {
        let allScopes = Set(scopes.keys).union(orphanedFlights.values.map(\.scope))
        fence(scopes: Array(allScopes))
        let tasks = orphanedFlights.values.map(\.task)
        for task in tasks { await task.value }
    }

    private func wait(
        scope: ObjectIdentifier,
        waiterID: UUID,
        loader: @escaping @Sendable () async throws -> [AlbumNode]
    ) async throws -> [AlbumNode] {
        try await withCheckedThrowingContinuation { continuation in
            var state = scopes[scope] ?? ScopeState()
            let now = ContinuousClock.now
            if let cached = state.cached, now < cached.expiresAt {
                continuation.resume(returning: cached.nodes)
                return
            }
            state.cached = nil
            if var flight = state.flight {
                flight.waiters[waiterID] = continuation
                state.flight = flight
                scopes[scope] = state
            } else {
                let flightID = UUID()
                let generation = state.generation
                state.flight = Flight(
                    id: flightID,
                    generation: generation,
                    task: nil,
                    waiters: [waiterID: continuation]
                )
                scopes[scope] = state
                let task = Task { [weak self] in
                    let result: Result<[AlbumNode], any Error>
                    do {
                        result = .success(try await loader())
                    } catch {
                        result = .failure(error)
                    }
                    await self?.complete(
                        scope: scope,
                        flightID: flightID,
                        generation: generation,
                        result: result
                    )
                }
                if var installed = scopes[scope], var flight = installed.flight,
                    flight.id == flightID
                {
                    flight.task = task
                    installed.flight = flight
                    scopes[scope] = installed
                } else {
                    task.cancel()
                }
            }
            if Task.isCancelled {
                cancelWaiter(scope: scope, waiterID: waiterID)
            }
        }
    }

    private func cancelWaiter(scope: ObjectIdentifier, waiterID: UUID) {
        guard var state = scopes[scope], var flight = state.flight,
            let continuation = flight.waiters.removeValue(forKey: waiterID)
        else { return }
        if flight.waiters.isEmpty {
            state.flight = nil
            if let task = flight.task {
                orphanedFlights[flight.id] = OrphanedFlight(scope: scope, task: task)
                task.cancel()
            }
        } else {
            state.flight = flight
        }
        scopes[scope] = state
        continuation.resume(throwing: CancellationError())
    }

    private func complete(
        scope: ObjectIdentifier,
        flightID: UUID,
        generation: UInt64,
        result: Result<[AlbumNode], any Error>
    ) {
        orphanedFlights.removeValue(forKey: flightID)
        guard var state = scopes[scope], state.generation == generation,
            let flight = state.flight, flight.id == flightID
        else { return }
        state.flight = nil
        if case .success(let nodes) = result {
            state.cached = CachedSnapshot(
                nodes: nodes,
                expiresAt: ContinuousClock.now + lifetime
            )
        }
        scopes[scope] = state
        for continuation in flight.waiters.values {
            switch result {
            case .success(let nodes): continuation.resume(returning: nodes)
            case .failure(let error): continuation.resume(throwing: error)
            }
        }
    }

    private func fence(scopes requestedScopes: [ObjectIdentifier]) {
        let requested = Set(requestedScopes)
        var waiters: [CheckedContinuation<[AlbumNode], any Error>] = []
        for scope in requested {
            guard var state = scopes[scope] else { continue }
            state.generation &+= 1
            state.cached = nil
            if let flight = state.flight {
                if let task = flight.task {
                    orphanedFlights[flight.id] = OrphanedFlight(scope: scope, task: task)
                    task.cancel()
                }
                waiters.append(contentsOf: flight.waiters.values)
                state.flight = nil
            }
            scopes[scope] = state
        }
        for flight in orphanedFlights.values where requested.contains(flight.scope) {
            flight.task.cancel()
        }
        waiters.forEach { $0.resume(throwing: CancellationError()) }
    }
}

/// Viewer reads of one node: the Info panel metadata and the album memberships of the same photo. Overlapping misses of
/// one client share one SDK `getNode`; each caller keeps its own mapping. Reads for a write (current memberships, merge
/// facts) never use it, because they need a read that starts after their own request.
typealias SDKPresentationNodeReads = SharedInFlightOperations<SDKPresentationNodeReadKey, DriveNode?>

struct SDKPresentationNodeReadKey: Hashable, Sendable {
    let client: ObjectIdentifier
    let volumeID: String
    let nodeID: String

    init(_ uid: SDKNodeUid, client: any SDKPhotoCatalogClient) {
        self.client = ObjectIdentifier(client)
        volumeID = uid.volumeID
        nodeID = uid.nodeID
    }
}

enum SDKNodeRead {
    private static func validate(_ node: DriveNode, for uid: SDKNodeUid) throws {
        let actual =
            switch node {
            case .album(let value): value.uid
            case .folder(let value): value.uid
            case .photo(let value): value.uid
            case .file(let value): value.uid
            }
        guard actual.volumeID == uid.volumeID, actual.nodeID == uid.nodeID else {
            throw SDKAlbumCatalogError.invalidNodeBatch
        }
    }

    /// One cancellable `getNode`. With `sharing`, an overlapping read of the same client and node joins it.
    static func node(
        _ uid: SDKNodeUid, client: any SDKPhotoCatalogClient, sharing: SDKPresentationNodeReads? = nil,
        measurement: SupportWorkMeasurementPass? = nil
    ) async throws -> DriveNode? {
        let read: @Sendable () async throws -> DriveNode? = {
            try await SDKCancellableOperation.run { token in
                measurement?.record(.nodeCallsStarted)
                let value = try await client.getNode(nodeUid: uid, cancellationToken: token)
                measurement?.record(.nodeCallsReturned)
                if let value { try validate(value, for: uid) }
                return value
            } cancel: { token in
                try? await client.cancelGetNode(cancellationToken: token)
            }
        }
        guard let sharing else { return try await read() }
        return try await sharing.run(.init(uid, client: client), operation: read)
    }

    /// The most UIDs that one `enumerateNodes` call carries.
    static let batchSize = PhotoUID.nodeBatchSize

    /// One entry for each requested UID, in request order, read with one `enumerateNodes` call for each batch
    /// and at most `limit` calls at once. The SDK answers every UID once, in no order, with the same rule as `getNode`:
    /// a node, a missing node, or the error of that node. A missing node is `nil`; the error of one node, a failed
    /// call and a missing, repeated or unrequested answer fail the whole read.
    /// A UID that the caller repeats gets an answer for each entry from the one answer of the call.
    static func nodes(
        _ uids: [SDKNodeUid], client: any SDKPhotoCatalogClient, limit: Int,
        measurement: SupportWorkMeasurementPass? = nil
    ) async throws -> [(SDKNodeUid, DriveNode?)] {
        let page = try await read(uids, client: client, limit: limit, measurement: measurement)
        if let failure = page.failure { throw failure }
        return page.nodes
    }

    /// Ranking and location reads can use partial answers. Strict callers go through nodes above.
    struct Page: Sendable {
        var nodes: [(SDKNodeUid, DriveNode?)] = []
        var failure: (any Error)?
    }

    static func read(
        _ uids: [SDKNodeUid], client: any SDKPhotoCatalogClient, limit: Int,
        measurement: SupportWorkMeasurementPass?
    ) async throws -> Page {
        guard let first = uids.first else { return Page() }
        if uids.count == 1 {
            return Page(nodes: [(first, try await node(first, client: client, measurement: measurement))])
        }
        let batches = stride(from: 0, to: uids.count, by: batchSize).map {
            Array(uids[$0..<min($0 + batchSize, uids.count)])
        }
        // Only interruptions stop concurrent calls. A node error must not hide another call's lost connection.
        let pages = try await BoundedConcurrency.throwingMap(batches, limit: limit) { batch in
            try await Self.batch(batch, client: client, measurement: measurement)
        }
        return Page(nodes: pages.flatMap(\.nodes), failure: pages.lazy.compactMap(\.failure).first)
    }

    /// Neither cancellation nor a request failure says anything about a single node.
    static func interruption(_ error: any Error) -> (any Error)? {
        if isCancellation(error) || FailureCancellation.isCancellation(error) { return CancellationError() }
        return ProtonFailureClassifier.isRequestLevelFailure(error) ? error : nil
    }

    private static func batch(
        _ uids: [SDKNodeUid], client: any SDKPhotoCatalogClient, measurement: SupportWorkMeasurementPass?
    ) async throws -> Page {
        var requestedIDs: Set<String> = []
        let requested = uids.filter { requestedIDs.insert($0.sdkCompatibleIdentifier).inserted }
        typealias Answer = IdentifiedResult<SDKNodeUid, DriveNode>
        let collector = SDKEnumerationCollector<Result<Answer, any Error>>()
        var failure: (any Error)?
        do {
            try await SDKCancellableOperation.run { token in
                measurement?.record(.nodeCallsStarted)
                try await client.enumerateNodes(
                    nodeUids: requested, cancellationToken: token, onNodeEnumerated: { collector.receive(.success($0)) }
                )
                measurement?.record(.nodeCallsReturned)
            } cancel: { token in
                try? await client.cancelEnumerateNodes(cancellationToken: token)
            }
        } catch {
            if let stop = interruption(error) { throw stop }
            failure = error
        }
        var byID: [String: Answer] = [:]
        var repeated: Set<String> = []
        for result in try collector.collected() {
            switch result {
            case .failure(let error):
                if let stop = interruption(error) { throw stop }
                failure = failure ?? error
            case .success(let answer):
                if let error = answer.error, let stop = interruption(error) { throw stop }
                let id = answer.uid.sdkCompatibleIdentifier
                if !requestedIDs.contains(id) { failure = SDKAlbumCatalogError.invalidNodeBatch }
                if byID.updateValue(answer, forKey: id) != nil { repeated.insert(id) }
            }
        }
        if let failure { return Page(failure: failure) }
        var page = Page()
        for uid in uids {
            do {
                let id = uid.sdkCompatibleIdentifier
                guard !repeated.contains(id) else { throw SDKAlbumCatalogError.invalidNodeBatch }
                switch byID[id] {
                case .success(_, let node)?:
                    try validate(node, for: uid)
                    page.nodes.append((uid, node))
                case .failure(_, let error)? where isMissing(error): page.nodes.append((uid, nil))
                case .failure(_, let error)?: throw error
                case nil: throw SDKAlbumCatalogError.missingNode(.init(volumeID: uid.volumeID, nodeID: uid.nodeID))
                }
            } catch { page.failure = page.failure ?? error }
        }
        return page
    }

    /// The SDK reports a node that does not exist, or that the user cannot reach, with this error of that node. Any
    /// other error of a node says that the node may still exist.
    static func isMissing(_ error: ProtonDriveSDKError) -> Bool {
        error.additionalErrorData is NodeNotFoundErrorData
    }

    static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || Task.isCancelled || ProtonFailureClassifier.containsSDKCancellation(error)
    }
}

/// SDK catalog/sharing/membership adapter. Enumerations publish only after their native
/// callback stream completes, and node hydration uses a bounded task group so a large catalog
/// cannot create one unbounded task per album.
struct SDKAlbumCatalogBackend: AlbumCatalogBackend {
    private let client: any SDKPhotoCatalogClient
    private let maximumConcurrentNodeLoads: Int
    private let admission: JoinedShutdownGate?
    private let sharedAlbumSnapshotCache: SDKSharedAlbumSnapshotCache
    private let presentationNodeReads: SDKPresentationNodeReads?
    private let requestCause: ProtonRequestCauseBinding?
    private let workMeasurements: SupportWorkMeasurements?

    init(
        client: any SDKPhotoCatalogClient,
        maximumConcurrentNodeLoads: Int = 4,
        admission: JoinedShutdownGate? = nil,
        sharedAlbumSnapshotCache: SDKSharedAlbumSnapshotCache = SDKSharedAlbumSnapshotCache(),
        presentationNodeReads: SDKPresentationNodeReads? = nil,
        requestCause: ProtonRequestCauseBinding? = nil,
        workMeasurements: SupportWorkMeasurements? = nil
    ) {
        self.client = client
        self.maximumConcurrentNodeLoads = max(1, maximumConcurrentNodeLoads)
        self.admission = admission
        self.sharedAlbumSnapshotCache = sharedAlbumSnapshotCache
        self.presentationNodeReads = presentationNodeReads
        self.requestCause = requestCause
        self.workMeasurements = workMeasurements
    }

    func listAlbums() async throws -> [AlbumSummary] {
        try await withAdmission {
            try await self.performListAlbums()
        }
    }

    private func performListAlbums() async throws -> [AlbumSummary] {
        let uids = try await enumerateAlbumUIDs()
        let nodes = try await loadNodes(uids)
        let albums = try nodes.compactMap { uid, node -> AlbumSummary? in
            guard let node else {
                throw SDKAlbumCatalogError.missingNode(Self.identifier(uid))
            }
            guard case .album(let album) = node else {
                throw SDKAlbumCatalogError.unexpectedOwnedNode(Self.identifier(uid))
            }
            guard album.trashTime == nil else { return nil }
            return Self.ownedSummary(album)
        }
        return albums.sorted(by: Self.ownedAlbumOrder)
    }

    func listSharedWithMeAlbums() async throws -> [SharedAlbumSummary] {
        try await withAdmission {
            try await self.performListSharedWithMeAlbums()
        }
    }

    private func performListSharedWithMeAlbums() async throws -> [SharedAlbumSummary] {
        let albums = try await sharedAlbumNodes().map(Self.sharedSummary)
        return albums.sorted(by: Self.sharedAlbumOrder)
    }

    /// Complete, volume-qualified locators for every currently accessible additional album source.
    /// Photo nodes can also appear in Shared with me and are deliberately ignored here.
    func librarySourceLocators() async throws -> [AlbumNodeIdentifier] {
        try await withAdmission {
            try await self.sharedAlbumNodes()
                .map { Self.identifier($0.uid) }
                .sorted(by: Self.identifierOrder)
        }
    }

    /// Complete membership enumeration for one source. `AlbumItem` proves only identity and capture time;
    /// richer fields stay unknown so no consumer can mistake a partial SDK contract for full metadata.
    func librarySourceItems(for album: AlbumNodeIdentifier) async throws -> [LibrarySourceItem] {
        try await withAdmission {
            let collector = SDKEnumerationCollector<AlbumItem>()
            let sdkUID = SDKNodeUid(volumeID: album.volumeID, nodeID: album.nodeID)
            let items = try await SDKCancellableOperation.run { token in
                try await client.enumerateAlbum(
                    albumUid: sdkUID,
                    cancellationToken: token,
                    onAlbumItemEnumerated: { result in collector.receive(result) }
                )
                return try collector.collected()
            } cancel: { token in
                try? await client.cancelEnumerateAlbum(cancellationToken: token)
            }
            return try items.map { item in
                guard item.captureTime.isFinite else {
                    throw SDKAlbumCatalogError.invalidCaptureTime(Self.identifier(item.nodeUid))
                }
                return LibrarySourceItem(
                    item: PhotoItem(
                        uid: Self.photoUID(item.nodeUid),
                        captureTime: Date(timeIntervalSince1970: item.captureTime),
                        mediaType: ""
                    ),
                    knownFields: [.captureTime]
                )
            }
        }
    }

    func leaveSharedAlbum(_ album: AlbumNodeIdentifier) async throws {
        try await withAdmission {
            try await self.performLeaveSharedAlbum(album)
        }
    }

    private func performLeaveSharedAlbum(_ album: AlbumNodeIdentifier) async throws {
        let uid = SDKNodeUid(volumeID: album.volumeID, nodeID: album.nodeID)
        try await SDKCancellableOperation.run { token in
            try await client.leaveSharedNode(nodeUid: uid, cancellationToken: token)
        } cancel: { token in
            try? await client.cancelLeaveSharedNode(cancellationToken: token)
        }
        await sharedAlbumSnapshotCache.invalidate(client: client)
        // A viewer read that started before the leave must not answer a later caller.
        await presentationNodeReads?.invalidate()
    }

    /// May join a viewer read of the same photo that is already running.
    func albumMemberships(
        for photoUIDs: [PhotoUID]
    ) async throws -> [PhotoUID: Set<AlbumNodeIdentifier>] {
        try await withAdmission {
            try await self.performAlbumMemberships(for: photoUIDs, sharing: self.presentationNodeReads)
        }
    }

    /// Starts its own read for every photo, never a running viewer read: a write depends on the answer.
    func currentAlbumMemberships(
        for photoUIDs: [PhotoUID]
    ) async throws -> [PhotoUID: Set<AlbumNodeIdentifier>] {
        try await withAdmission {
            try await self.performAlbumMemberships(for: photoUIDs, sharing: nil)
        }
    }

    private func performAlbumMemberships(
        for photoUIDs: [PhotoUID], sharing: SDKPresentationNodeReads?
    ) async throws -> [PhotoUID: Set<AlbumNodeIdentifier>] {
        let uniqueUIDs = Array(Set(photoUIDs))
        let sdkUIDs = uniqueUIDs.map { SDKNodeUid(volumeID: $0.volumeID, nodeID: $0.nodeID) }
        let nodes = try await loadNodes(sdkUIDs, sharing: sharing)
        var result: [PhotoUID: Set<AlbumNodeIdentifier>] = [:]
        result.reserveCapacity(nodes.count)
        for (sdkUID, node) in nodes {
            guard let node else {
                throw SDKAlbumCatalogError.missingNode(Self.identifier(sdkUID))
            }
            guard case .photo(let photo) = node else {
                throw SDKAlbumCatalogError.unexpectedPhotoNode(Self.identifier(sdkUID))
            }
            let uid = PhotoUID(volumeID: sdkUID.volumeID, nodeID: sdkUID.nodeID)
            result[uid] = Set(photo.albumUids.map(Self.identifier))
        }
        return result
    }

    /// Read each distinct photo once per call. Strict proofs require every requested node.
    func nodeFacts(of photoUIDs: [PhotoUID]) async throws -> [PhotoUID: ExactDuplicateNodeFacts] {
        try await facts(of: photoUIDs, ranking: false).members
    }

    func rankingFacts(of photoUIDs: [PhotoUID]) async throws -> DuplicateRankingFacts {
        try await facts(of: photoUIDs, ranking: true)
    }

    private func facts(of photoUIDs: [PhotoUID], ranking: Bool) async throws -> DuplicateRankingFacts {
        try await withAdmission {
            try await WorkMeasurementOperation.run(.nodeFactsBatch, collector: self.workMeasurements) { measurement in
                measurement?.record(.nodesRequested, count: photoUIDs.count)
                let uniqueUIDs = Array(Set(photoUIDs))
                measurement?.record(.nodesUnique, count: uniqueUIDs.count)
                let sdkUIDs = uniqueUIDs.map { SDKNodeUid(volumeID: $0.volumeID, nodeID: $0.nodeID) }
                let page = try await SDKNodeRead.read(
                    sdkUIDs, client: self.client, limit: self.maximumConcurrentNodeLoads, measurement: measurement)
                if !ranking, let failure = page.failure { throw failure }
                var facts: [PhotoUID: ExactDuplicateNodeFacts] = [:]
                for (sdkUID, node) in page.nodes {
                    let fact: ExactDuplicateNodeFacts
                    switch node {
                    case .photo(let photo):
                        fact = .init(
                            isShared: photo.isShared || photo.isSharedByUrl, byteSize: photo.activeRevision.claimedSize,
                            albums: photo.albumUids.map {
                                SeriesAlbumReference(volumeID: $0.volumeID, albumID: $0.nodeID)
                            },
                            fingerprint: SDKPhotoMetadataReader.fingerprint(
                                captureTime: photo.captureTime, name: photo.name, mimeType: photo.mediaType,
                                revision: photo.activeRevision),
                            hasUnreadableDetails: SDKPhotoMetadataReader.hasUnreadableDetails(
                                photo.activeRevision, nodeErrors: photo.errors) || !photo.captureTime.isFinite,
                            storedDetails: SDKPhotoMetadataReader.storedDetails(photo.activeRevision),
                            isFavorite: photo.tags.contains(.favorites), categoryTags: Set(photo.tags.map(\.rawValue)),
                            relatedFileCount: photo.relatedPhotoUids.count)
                    case .file(let file):
                        // A plain file has no capture time, so two files cannot prove the same metadata.
                        fact = .init(
                            isShared: file.isShared || file.isSharedByUrl, byteSize: file.activeRevision.claimedSize,
                            fingerprint: .matchingOnly(PhotoUID(volumeID: sdkUID.volumeID, nodeID: sdkUID.nodeID)))
                    case .album where ranking, .folder where ranking, nil where ranking: continue
                    case .album, .folder: throw SDKAlbumCatalogError.unexpectedPhotoNode(Self.identifier(sdkUID))
                    case nil: throw SDKAlbumCatalogError.missingNode(Self.identifier(sdkUID))
                    }
                    facts[PhotoUID(volumeID: sdkUID.volumeID, nodeID: sdkUID.nodeID)] = fact
                }
                // Count the facts the caller receives: a batch that throws midway delivers no facts at all.
                measurement?.record(.factsCreated, count: facts.count)
                return DuplicateRankingFacts(facts)
            }
        }
    }

    private func withAdmission<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await RequestAdmission(gate: admission, requestCause: requestCause).run(operation)
    }

    private func enumerateAlbumUIDs() async throws -> [SDKNodeUid] {
        let collector = SDKEnumerationCollector<SDKNodeUid>()
        return try await SDKCancellableOperation.run { token in
            try await client.enumerateAlbumNodeUids(
                cancellationToken: token,
                onNodeUidEnumerated: { result in collector.receive(result) }
            )
            return try collector.collected()
        } cancel: { token in
            try? await client.cancelEnumerateAlbumNodeUids(cancellationToken: token)
        }
    }

    private func enumerateSharedWithMeUIDs() async throws -> [SDKNodeUid] {
        let collector = SDKEnumerationCollector<SDKNodeUid>()
        return try await SDKCancellableOperation.run { token in
            try await client.enumerateSharedWithMeNodeUids(
                cancellationToken: token,
                onNodeUidEnumerated: { result in collector.receive(result) }
            )
            return try collector.collected()
        } cancel: { token in
            try? await client.cancelEnumerateSharedWithMeNodeUids(cancellationToken: token)
        }
    }

    private func sharedAlbumNodes() async throws -> [AlbumNode] {
        try await sharedAlbumSnapshotCache.value(client: client) {
            try await loadSharedAlbumNodes()
        }
    }

    private func loadSharedAlbumNodes() async throws -> [AlbumNode] {
        let uids = try await enumerateSharedWithMeUIDs()
        let nodes = try await loadNodes(uids)
        return try nodes.compactMap { uid, node in
            guard let node else {
                throw SDKAlbumCatalogError.missingNode(Self.identifier(uid))
            }
            switch node {
            case .album(let album):
                return album.trashTime == nil ? album : nil
            case .photo:
                return nil
            case .folder, .file:
                throw SDKAlbumCatalogError.unexpectedSharedNode(Self.identifier(uid))
            }
        }
    }

    private func loadNodes(
        _ uids: [SDKNodeUid], sharing: SDKPresentationNodeReads? = nil, measurement: SupportWorkMeasurementPass? = nil
    ) async throws -> [(SDKNodeUid, DriveNode?)] {
        let client = client
        guard let sharing else {
            return try await SDKNodeRead.nodes(
                uids, client: client, limit: maximumConcurrentNodeLoads, measurement: measurement)
        }
        // Only display memberships use sharing. They map by UID, so join active viewer reads first.
        if uids.count == 1, let uid = uids.first {
            return [(uid, try await SDKNodeRead.node(uid, client: client, sharing: sharing, measurement: measurement))]
        }
        let (running, generation) = await sharing.runningIndices(in: uids.map { .init($0, client: client) })
        let active = Set(running)
        let misses = uids.indices.filter { !active.contains($0) }.map { uids[$0] }
        let singles = misses.count == 1 ? uids : running.map { uids[$0] }
        var result = try await BoundedConcurrency.throwingMap(singles, limit: maximumConcurrentNodeLoads) { uid in
            (uid, try await SDKNodeRead.node(uid, client: client, sharing: sharing, measurement: measurement))
        }
        if misses.count > 1 {
            result += try await SDKNodeRead.nodes(
                misses, client: client, limit: maximumConcurrentNodeLoads, measurement: measurement)
        }
        guard await sharing.generation == generation else { throw CancellationError() }
        return result
    }

    private static func ownedSummary(_ album: AlbumNode) -> AlbumSummary {
        let name = resolvedName(album.name)
        return AlbumSummary(
            id: album.uid.nodeID,
            volumeID: album.uid.volumeID,
            title: name.value,
            photoCount: Int(clamping: album.photoCount),
            coverPhotoID: album.coverPhotoNodeUid?.nodeID,
            coverPhotoUID: album.coverPhotoNodeUid.map(Self.photoUID),
            lastActivityTime: album.lastActivityTime.map(Date.init(timeIntervalSince1970:)),
            isShared: album.isShared,
            isSharedByURL: album.isSharedByUrl,
            isMetadataDegraded: name.isDegraded || !album.errors.isEmpty
        )
    }

    private static func sharedSummary(_ album: AlbumNode) -> SharedAlbumSummary {
        let name = resolvedName(album.name)
        return SharedAlbumSummary(
            node: identifier(album.uid),
            title: name.value,
            photoCount: Int(clamping: album.photoCount),
            coverPhotoID: album.coverPhotoNodeUid?.nodeID,
            coverPhotoUID: album.coverPhotoNodeUid.map(Self.photoUID),
            owner: album.ownedBy.email ?? album.ownedBy.organization,
            lastActivityTime: album.lastActivityTime.map(Date.init(timeIntervalSince1970:)),
            isSharedByURL: album.isSharedByUrl,
            isMetadataDegraded: name.isDegraded || !album.errors.isEmpty,
            role: role(album.directRole),
            invitation: album.membership.map { invitation($0) }
        )
    }

    /// `directRole` is the effective role. `membership.role` is kept only as invitation metadata.
    static func role(_ role: MemberRole) -> SharedAlbumRole {
        switch role {
        case .inherited: .inherited
        case .viewer: .viewer
        case .editor: .editor
        case .admin: .admin
        }
    }

    static func invitation(_ membership: Membership, now: Date = Date()) -> SharedAlbumInvitation {
        SharedAlbumInvitation(
            role: role(membership.role),
            sharedBy: membership.sharedBy.emailAddress,
            isSharedByVerified: membership.sharedBy.signatureVerificationError == nil,
            inviteTime: SharedAlbumInvitation.plausibleInviteTime(membership.inviteTime, now: now)
        )
    }

    private static func resolvedName(
        _ result: Result<String, ProtonDriveSDKDriveError>
    ) -> (value: String, isDegraded: Bool) {
        switch result {
        case .success(let value) where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            (value, false)
        default:
            (L10n.string("upload.album_label"), true)
        }
    }

    private static func ownedAlbumOrder(_ lhs: AlbumSummary, _ rhs: AlbumSummary) -> Bool {
        let nameOrder = lhs.title.localizedStandardCompare(rhs.title)
        return nameOrder == .orderedSame ? lhs.id < rhs.id : nameOrder == .orderedAscending
    }

    private static func sharedAlbumOrder(_ lhs: SharedAlbumSummary, _ rhs: SharedAlbumSummary) -> Bool {
        let nameOrder = lhs.title.localizedStandardCompare(rhs.title)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        if lhs.node.volumeID != rhs.node.volumeID { return lhs.node.volumeID < rhs.node.volumeID }
        return lhs.node.nodeID < rhs.node.nodeID
    }

    private static func identifierOrder(_ lhs: AlbumNodeIdentifier, _ rhs: AlbumNodeIdentifier) -> Bool {
        if lhs.volumeID != rhs.volumeID {
            return lhs.volumeID.utf8.lexicographicallyPrecedes(rhs.volumeID.utf8)
        }
        return lhs.nodeID.utf8.lexicographicallyPrecedes(rhs.nodeID.utf8)
    }

    private static func identifier(_ uid: SDKNodeUid) -> AlbumNodeIdentifier {
        AlbumNodeIdentifier(volumeID: uid.volumeID, nodeID: uid.nodeID)
    }

    private static func photoUID(_ uid: SDKNodeUid) -> PhotoUID {
        PhotoUID(volumeID: uid.volumeID, nodeID: uid.nodeID)
    }
}
