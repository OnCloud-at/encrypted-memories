import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import UploadCore

/// Test doubles that do not care about the network keep a reservation that coordinates with nothing. Production
/// uploaders have no such default: the compiler makes each of them choose its admission.
extension PhotoUploading {
    func reserveNetwork(allowsExpensiveNetwork: Bool) async throws -> UploadNetworkReservation {
        try await UploadNetworkAdmission().reserve(allowsExpensiveNetwork: allowsExpensiveNetwork)
    }
}

extension BackupIssueRecord {
    /// The stored text of this record with its JSON keys in the given order. The encoder fixes no key order, so any
    /// order can reach a store; a test that compares stored text instead of records fails on it (#1652).
    func keyOrderedValue(descending: Bool) throws -> String {
        let payload = try XCTUnwrap(
            Data(base64Encoded: String(persistedValue.dropFirst(Self.storagePrefix.count))))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let keys = object.keys.sorted()
        let body = try (descending ? Array(keys.reversed()) : keys).map { key in
            let value = try JSONSerialization.data(withJSONObject: object[key]!, options: [.fragmentsAllowed])
            return "\"\(key)\":" + String(decoding: value, as: UTF8.self)
        }.joined(separator: ",")
        return Self.storagePrefix + Data("{\(body)}".utf8).base64EncodedString()
    }
}

actor UploadTestBarrier {
    private let participantCount: Int
    private var arrived = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(participantCount: Int) {
        self.participantCount = participantCount
    }

    func arriveAndWait() async {
        arrived += 1
        if arrived == participantCount {
            let continuations = waiters
            waiters.removeAll(keepingCapacity: false)
            continuations.forEach { $0.resume() }
            return
        }

        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

/// Access the owned connection from tests without adding a production observation hook.
func withDeniedSQLiteSelect(in store: Any, _ body: () throws -> Void) throws {
    try withSQLiteAuthorization(
        in: store,
        authorizing: { action, _, _ in
            action == SQLITE_SELECT ? SQLITE_DENY : SQLITE_OK
        }, body)
}

func testUID(_ name: String) -> PhotoUID { PhotoUID(volumeID: "vol", nodeID: "node-\(name)") }

/// In-memory `PhotoUploading` for exercising the queue/state-machine without any SDK. Tracks
/// concurrency, start order, and control-plane calls; can fail named files and deliver phase progress.
final class MockUploader: PhotoUploading, @unchecked Sendable {
    let capabilities: UploadBackendCapabilities

    private let lock = NSLock()
    private var concurrent = 0
    private var _peakConcurrent = 0
    private var _startedOrder: [String] = []
    private var _requests: [PhotoUploadRequest] = []
    private var _cancelledTokens: [UUID] = []
    private var _pausedTokens: [UUID] = []
    private var _resumedTokens: [UUID] = []
    private var transientFailures: [String: Int]  // name to number of initial attempts to fail
    private var networkFailures: [String: Int]  // name to initial NSURLErrorTimedOut attempts
    private var serviceFailures: [String: Int]  // name to initial HTTP 5xx/429-style attempts

    private let workDuration: Duration
    private let deliverProgress: Bool
    private let failNames: Set<String>
    private let beforeNetworkReservation: @Sendable () -> Void
    /// Like the production uploader, one admission for every upload of this uploader.
    let admission = UploadNetworkAdmission()
    private var _uploadsWithoutTheirReservation: [String] = []
    /// Names of uploads that started without an active reservation of `admission` for their network kind.
    var uploadsWithoutTheirReservation: [String] { lock.withLock { _uploadsWithoutTheirReservation } }

    /// How long a test waits for a reservation before it fails. A reservation that nobody releases would otherwise
    /// keep the test, and the build lane behind it, waiting for good.
    var reservationTimeout: Duration = .seconds(20)
    private var _reserveCalls = 0
    /// How often a caller asked for a reservation. A transfer that the watchdog ends asks again for its next attempt.
    var reserveCalls: Int { lock.withLock { _reserveCalls } }

    func reserveNetwork(allowsExpensiveNetwork: Bool) async throws -> UploadNetworkReservation {
        lock.withLock { _reserveCalls += 1 }
        beforeNetworkReservation()
        let timeout = reservationTimeout
        let admission = admission
        return try await withThrowingTaskGroup(of: UploadNetworkReservation?.self) { group in
            group.addTask { try await admission.reserve(allowsExpensiveNetwork: allowsExpensiveNetwork) }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            let first: UploadNetworkReservation?
            do {
                first = try await group.next() ?? nil
            } catch {
                group.cancelAll()
                await Self.releaseLateReservations(of: &group)
                throw error
            }
            group.cancelAll()
            await Self.releaseLateReservations(of: &group)
            if let first { return first }
            throw UploadError.backend("The test uploader waited \(timeout) for its network reservation")
        }
    }

    /// A reservation that arrives while the wait ends goes back at once, so no test keeps a place by accident.
    private static func releaseLateReservations(
        of group: inout ThrowingTaskGroup<UploadNetworkReservation?, any Error>
    ) async {
        while true {
            do {
                guard let late = try await group.next() else { return }
                late?.release()
            } catch {
                continue
            }
        }
    }

    init(
        capabilities: UploadBackendCapabilities = .init(
            canUpload: true, supportsCancel: true,
            supportsPauseResume: true, supportsResumeAcrossRelaunch: false),
        workDuration: Duration = .milliseconds(20),
        deliverProgress: Bool = true,
        failNames: Set<String> = [],
        transientFailures: [String: Int] = [:],
        networkFailures: [String: Int] = [:],
        serviceFailures: [String: Int] = [:],
        beforeNetworkReservation: @escaping @Sendable () -> Void = {}
    ) {
        self.capabilities = capabilities
        self.workDuration = workDuration
        self.deliverProgress = deliverProgress
        self.failNames = failNames
        self.transientFailures = transientFailures
        self.networkFailures = networkFailures
        self.serviceFailures = serviceFailures
        self.beforeNetworkReservation = beforeNetworkReservation
    }

    private var _rejectedNames: Set<String> = []
    /// Names that Proton refuses with HTTP 422 on every upload, until a test removes them.
    var rejectedNames: Set<String> {
        get { lock.withLock { _rejectedNames } }
        set { lock.withLock { _rejectedNames = newValue } }
    }

    private var _remoteCapacityBytes: Int64?
    /// Remaining account storage the capacity check reports; nil means unknown, so every upload proceeds.
    var remoteCapacityBytes: Int64? {
        get { lock.withLock { _remoteCapacityBytes } }
        set { lock.withLock { _remoteCapacityBytes = newValue } }
    }

    private var refreshes = 0
    var quotaRefreshes: Int { lock.withLock { refreshes } }
    func remainingDriveBytes(refresh: Bool) async -> Int64? {
        if refresh { lock.withLock { refreshes += 1 } }
        return remoteCapacityBytes
    }

    func ensureRemoteCapacity(forBytes bytes: Int64, filename: String) async throws {
        guard let capacity = remoteCapacityBytes, bytes > capacity else { return }
        throw UploadError.accountStorageFull(filename, requiredBytes: bytes, availableBytes: capacity)
    }

    var peakConcurrent: Int { lock.withLock { _peakConcurrent } }
    var startedOrder: [String] { lock.withLock { _startedOrder } }
    var cancelledTokens: [UUID] { lock.withLock { _cancelledTokens } }
    /// Every request that reached the backend - lets dedupe tests assert corrected names and
    /// `expectedSHA1` pass-through.
    var requests: [PhotoUploadRequest] { lock.withLock { _requests } }

    private var _uploaded: [(request: PhotoUploadRequest, uid: PhotoUID)] = []
    private var _distinctNodesForRepeatedNames = false
    /// Like the server, gives a new photo to each upload of a name that uploaded before: `node-NAME#2` and so on.
    /// Off by default, so a repeated name keeps `testUID(name)`.
    var distinctNodesForRepeatedNames: Bool {
        get { lock.withLock { _distinctNodesForRepeatedNames } }
        set { lock.withLock { _distinctNodesForRepeatedNames = newValue } }
    }
    /// Every finished upload with the photo it created.
    var uploaded: [(request: PhotoUploadRequest, uid: PhotoUID)] { lock.withLock { _uploaded } }

    func upload(
        _ request: PhotoUploadRequest, onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        let reserved =
            request.networkReservation.map {
                $0.isActive && admission.issued($0) && $0.allowsExpensiveNetwork == request.allowsExpensiveNetwork
            } ?? false
        lock.withLock {
            concurrent += 1
            _peakConcurrent = max(_peakConcurrent, concurrent)
            _startedOrder.append(request.name)
            _requests.append(request)
            if !reserved { _uploadsWithoutTheirReservation.append(request.name) }
        }
        defer { lock.withLock { concurrent -= 1 } }

        if deliverProgress {
            onProgress(UploadProgress(phase: .preparing))
            try await Task.sleep(for: .milliseconds(6))
            onProgress(UploadProgress(phase: .hashing))
            try await Task.sleep(for: .milliseconds(6))
            onProgress(UploadProgress(phase: .uploading, fraction: 0.5))
            try await Task.sleep(for: .milliseconds(6))
            onProgress(UploadProgress(phase: .uploading, fraction: 1.0))
            try await Task.sleep(for: .milliseconds(20))
        } else if workDuration > .zero {
            try await Task.sleep(for: workDuration)
        } else {
            try Task.checkCancellation()
        }

        let transient: Int = lock.withLock {
            let t = transientFailures[request.name] ?? 0
            if t > 0 { transientFailures[request.name] = t - 1 }
            return t
        }
        if transient > 0 { throw UploadError.backend("transient failure for \(request.name)") }
        let network: Int = lock.withLock {
            let count = networkFailures[request.name] ?? 0
            if count > 0 { networkFailures[request.name] = count - 1 }
            return count
        }
        if network > 0 { throw URLError(.timedOut) }
        let service: Int = lock.withLock {
            let count = serviceFailures[request.name] ?? 0
            if count > 0 { serviceFailures[request.name] = count - 1 }
            return count
        }
        if service > 0 { throw UploadError.retryableBackend(code: 503, message: "service unavailable") }
        if rejectedNames.contains(request.name) { throw UploadError.serviceRejected(code: 422) }
        if failNames.contains(request.name) { throw UploadError.backend("mock failure for \(request.name)") }
        return lock.withLock {
            let earlier = _uploaded.filter { $0.request.name == request.name }.count
            let base = testUID(request.name)
            let uid =
                _distinctNodesForRepeatedNames && earlier > 0
                ? PhotoUID(volumeID: base.volumeID, nodeID: "\(base.nodeID)#\(earlier + 1)") : base
            _uploaded.append((request, uid))
            return uid
        }
    }

    func cancel(token: UUID) async { lock.withLock { _cancelledTokens.append(token) } }
    func pause(token: UUID) async throws { lock.withLock { _pausedTokens.append(token) } }
    func resume(token: UUID) async throws { lock.withLock { _resumedTokens.append(token) } }
}

/// In-memory `AlbumAttaching`. Resolves/creates albums and records adds/covers; can fail the add step
/// to exercise partial-success handling.
final class MockAlbumAttaching: AlbumAttaching, @unchecked Sendable {
    private let lock = NSLock()
    let canCreate: Bool
    let canAdd: Bool
    let failAdd: Bool
    private var _createdNames: [String] = []
    private var _added: [(PhotoUID, String)] = []
    private var _covers: [(String, PhotoUID)] = []

    init(canCreate: Bool = true, canAdd: Bool = true, failAdd: Bool = false) {
        self.canCreate = canCreate
        self.canAdd = canAdd
        self.failAdd = failAdd
    }

    func resolveAlbum(for target: UploadDestination.Target) async throws -> String? {
        switch target {
        case .library:
            return nil
        case .existingAlbum(let id, _):
            guard canAdd else { throw UploadError.albumStep("add unsupported") }
            return id
        case .newAlbum(let name):
            guard canCreate else { throw UploadError.albumStep("create unsupported") }
            let n = lock.withLock {
                _createdNames.append(name)
                return _createdNames.count
            }
            return "new-album-\(n)"
        }
    }

    func addPhoto(_ uid: PhotoUID, to albumID: String) async throws {
        if failAdd { throw UploadError.backend("album add failed") }
        lock.withLock { _added.append((uid, albumID)) }
    }

    func setCover(albumID: String, photo: PhotoUID) async throws {
        lock.withLock { _covers.append((albumID, photo)) }
    }

    var createdNames: [String] { lock.withLock { _createdNames } }
    var addedSnapshot: [(PhotoUID, String)] { lock.withLock { _added } }
}

/// Records every state each item passes through (deduping consecutive repeats) for state-machine assertions.
final class StateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var sequences: [UploadQueueItemID: [UploadItemState]] = [:]

    func record(_ items: [UploadItem]) {
        lock.withLock {
            for item in items {
                var seq = sequences[item.id] ?? []
                if seq.last != item.state { seq.append(item.state) }
                sequences[item.id] = seq
            }
        }
    }

    func sequence(_ id: UploadQueueItemID) -> [UploadItemState] {
        lock.withLock { sequences[id] ?? [] }
    }
}

final class UploadCompletionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [UploadCompletedEvent] = []

    func record(_ event: UploadCompletedEvent) {
        lock.withLock { _events.append(event) }
    }

    var events: [UploadCompletedEvent] {
        lock.withLock { _events }
    }
}

extension UploadBackupSyncQueueStore {
    var restoredCompoundReopener: (@Sendable (UploadBackupSyncQueueEntry, Date) -> Bool?)? { nil }

    func updateDismissedSourceRecheck(
        _ entry: UploadBackupSyncQueueEntry, matchingState: UploadBackupSyncQueueState, matchingLastError: String?
    ) -> Bool? { nil }

    func removeMissingSource(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        remove(source: source, revision: revision)
    }

    func missingSourceDiscardGeneration() -> Int64? { 0 }
    func sourcesWithEntries(
        _ sources: [UploadSourceIdentity], outside excludedStates: [UploadBackupSyncQueueState]
    ) -> Set<UploadSourceIdentity>? { nil }
    func insertMissingSources(_ entries: [UploadBackupSyncQueueEntry]) -> Bool { false }

    func claimRunnable(limit: Int, claimedAt: Date) -> [UploadBackupSyncQueueEntry]? {
        claimRunnable(limit: limit, claimedAt: claimedAt, excludingSourcesOf: [])
    }

    /// A store without a local read failure list claims in the normal order and knows nothing about the rows.
    func claimRunnableOrderingLocalReadFailuresLast(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?, deferringGraceVideos videoIDs: Set<String>
    ) -> [UploadBackupClaimedEntry]? {
        claimRunnable(
            limit: limit, claimedAt: claimedAt, excludingSourcesOf: excludedSources, admittingFiles: files,
            deferringGraceVideos: videoIDs
        )?.map {
            UploadBackupClaimedEntry(entry: $0, localReadFailure: .unknown)
        }
    }

    func loadLocalReadFailureHints(_ sources: [UploadSourceIdentity]) -> Bool { false }
    func addLocalReadFailureHints(_ sources: [UploadSourceIdentity]) -> Bool { false }
    func dropLocalReadFailureHints() {}

    func upsertBatch(_ entries: [UploadBackupSyncQueueEntry]) -> Bool {
        entries.allSatisfy(upsert)
    }

    func entriesWithRemoteCommitReconciliation(limit: Int) throws -> [UploadBackupSyncQueueEntry] {
        guard isOperational() else { throw UploadRemoteCommitRecoveryError.storeUnavailable }
        let limit = max(1, limit)
        var result: [UploadBackupSyncQueueEntry] = []
        result.reserveCapacity(limit)
        for state in UploadBackupSyncQueueState.allCases {
            // Generic test stores cannot express a receipt predicate. Inspect their complete state
            // slice so ordinary rows ahead of a receipt cannot make a complete scan look empty;
            // the production SQLite store overrides this with a bounded WHERE/limit query.
            let rows: [UploadBackupSyncQueueEntry]
            do { rows = try decisionEntries(in: state, updatedBefore: .distantFuture, limit: .max) } catch {
                throw UploadRemoteCommitRecoveryError.storeUnavailable
            }
            for entry in rows {
                if entry.remoteCommitReconciliation != nil {
                    result.append(entry)
                    if result.count == limit { return result }
                }
            }
        }
        guard isOperational() else { throw UploadRemoteCommitRecoveryError.storeUnavailable }
        return result
    }

    /// A store without a stamp is always read again.
    func changeToken() -> UploadBackupSyncQueueChangeToken? { nil }

    /// A test store holds no runtime issue; its answer is proven by its health after the read.
    func decisionRuntimeIssue(for key: BackupRuntimeIssueKey) throws -> BackupIssueRecord? {
        guard isOperational() else { throw SQLiteStoreUnknownReadError() }
        return nil
    }

    @discardableResult
    func setRuntimeIssue(_ issue: BackupIssueRecord?, for key: BackupRuntimeIssueKey) -> Bool { true }

    @discardableResult
    func markNeedsRemoteReconciliation(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        reconciliation: UploadRemoteCommitReconciliation,
        lastError: String?,
        updatedAt: Date
    ) -> Bool {
        guard var entry = (try? entry(for: source, revision: revision)) ?? nil else { return false }
        entry.state = .needsRemoteReconciliation
        entry.lastError = lastError
        entry.remoteCommitReconciliation = reconciliation
        entry.updatedAt = updatedAt
        return upsert(entry)
    }

    @discardableResult
    func makeRetryableWorkEligible(updatedAt: Date) -> Int {
        var changed = 0
        for state in [
            UploadBackupSyncQueueState.failed,
            .blockedByDraft,
            .discovered,
            .queuedForUpload,
            .needsRemoteReconciliation,
        ] {
            for entry in entriesForTesting(in: state, updatedBefore: .distantFuture, limit: .max) {
                guard !entry.isDismissedSourceRecheck else { continue }
                let target: UploadBackupSyncQueueState =
                    switch state {
                    case .failed, .blockedByDraft: .discovered
                    default: state
                    }
                if updateState(
                    source: entry.source,
                    revision: entry.revision,
                    state: target,
                    attempts: state == .failed ? 0 : nil,
                    lastError: entry.lastError,
                    updatedAt: updatedAt
                ) {
                    changed += 1
                }
            }
        }
        return changed
    }

    func removeUnsavedEarlierRevisions(
        of source: UploadSourceIdentity, through revision: UploadBackupRevision, except kept: UploadBackupRevision
    ) -> Bool {
        true
    }

    func removeUnsavedEarlierRevisions(of entries: [UploadBackupSyncQueueEntry]) -> Bool {
        for entry in entries {
            guard removeUnsavedEarlierRevisions(of: entry.source, through: entry.revision, except: entry.revision)
            else {
                return false
            }
        }
        return true
    }

    /// Read-only view of every runnable row through the store's own state reads; claiming would change the rows.
    func runnableEntries() -> [UploadBackupSyncQueueEntry] {
        UploadBackupSyncQueueManifestStore.runnableStates.flatMap {
            entriesForTesting(in: UploadBackupSyncQueueState(rawValue: $0)!, updatedBefore: .distantFuture, limit: .max)
        }
    }
}

extension UploadBackupSyncQueueStore {
    /// The complete reads of a test that inspects rows. A read that fails fails the test and answers absent, so a test
    /// never takes a failed read for absence without saying so.
    private func readForTesting<Value>(
        _ fallback: Value, file: StaticString, line: UInt, _ read: () throws -> Value
    ) -> Value {
        do { return try read() } catch {
            XCTFail("The test queue read failed: \(error)", file: file, line: line)
            return fallback
        }
    }

    func nextRunnableDateForTesting(
        excludingSourcesOf excludedSources: [UploadSourceIdentity] = [], file: StaticString = #filePath,
        line: UInt = #line
    ) -> Date? {
        readForTesting(nil, file: file, line: line) {
            try decisionNextRunnableDate(excludingSourcesOf: excludedSources)
        }
    }

    func earliestRunnableEntryForTesting(
        file: StaticString = #filePath, line: UInt = #line
    )
        -> UploadBackupSyncQueueEntry?
    {
        readForTesting(nil, file: file, line: line) { try decisionEarliestRunnableEntry() }
    }

    func earliestEntryForTesting(
        in state: UploadBackupSyncQueueState, file: StaticString = #filePath, line: UInt = #line
    ) -> UploadBackupSyncQueueEntry? {
        readForTesting(nil, file: file, line: line) { try decisionEarliestEntry(in: state) }
    }

    func entriesForTesting(
        in state: UploadBackupSyncQueueState, updatedBefore: Date, limit: Int, file: StaticString = #filePath,
        line: UInt = #line
    ) -> [UploadBackupSyncQueueEntry] {
        readForTesting([], file: file, line: line) {
            try decisionEntries(in: state, updatedBefore: updatedBefore, limit: limit)
        }
    }

    func runtimeIssueForTesting(
        for key: BackupRuntimeIssueKey, file: StaticString = #filePath, line: UInt = #line
    ) -> BackupIssueRecord? {
        readForTesting(nil, file: file, line: line) { try decisionRuntimeIssue(for: key) }
    }
}

extension XCTestCase {
    /// Polls `manager.snapshot()` until `predicate` holds or the timeout elapses.
    @discardableResult
    func waitUntil(
        _ manager: UploadManager,
        timeout: Duration = .seconds(5),
        _ predicate: @escaping @Sendable ([UploadItem]) -> Bool
    ) async -> [UploadItem] {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let snap = await manager.snapshot()
            if predicate(snap) { return snap }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await manager.snapshot()
    }

    @discardableResult
    func waitForAllTerminal(_ manager: UploadManager, timeout: Duration = .seconds(5)) async -> [UploadItem] {
        await waitUntil(manager, timeout: timeout) { items in
            !items.isEmpty && items.allSatisfy { $0.state.isTerminal }
        }
    }
}

/// Creates `count` tiny real files with the given names in a fresh temp dir; returns their URLs.
func makeTempFiles(_ names: [String], in dir: URL) throws -> [URL] {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return try names.map { name in
        let url = dir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }
}

func withDeniedSQLitePragma(in store: Any, _ body: () throws -> Void) throws {
    try withSQLiteAuthorization(
        in: store,
        authorizing: { action, _, _ in
            action == SQLITE_PRAGMA ? SQLITE_DENY : SQLITE_OK
        }, body)
}

/// Records a failed test read even when a notification callback cannot throw.
func queueEntryForTesting(
    in queue: any UploadBackupSyncQueueStore, source: UploadSourceIdentity, revision: UploadBackupRevision,
    file: StaticString = #filePath, line: UInt = #line
) -> UploadBackupSyncQueueEntry? {
    do { return try queue.entry(for: source, revision: revision) } catch {
        XCTFail("The test queue read failed: \(error)", file: file, line: line)
        return nil
    }
}

extension UploadBackupSyncQueueStore {
    /// The keyed read of a test that inspects one row. A read that fails throws, so a test cannot take a failed read
    /// for an absent row; a test that expects absence says so through `queueEntryForTesting` or `decisionEntry`.
    func entry(for source: UploadSourceIdentity, revision: UploadBackupRevision) throws -> UploadBackupSyncQueueEntry? {
        switch try decisionEntry(for: source, revision: revision) {
        case .found(let row): return row
        case .absent: return nil
        case .unknown: throw SQLiteStoreUnknownReadError()
        }
    }
}

/// State-store fakes keep their single-row probes in the test target. Production stores implement the batch contract.
protocol UploadBackupStateTestStore: UploadBackupStateStore {
    func record(for source: UploadSourceIdentity, revision: UploadBackupRevision) -> UploadBackupAssetRecord?
    func hasAnyRecord(for source: UploadSourceIdentity) -> Bool
}

extension UploadBackupStateTestStore {
    func lookupBatch(_ snapshots: [UploadBackupAssetSnapshot]) -> [UploadBackupStateLookup] {
        snapshots.map { snapshot in
            let direct = record(for: snapshot.source, revision: snapshot.revision)
            let editRecord: UploadBackupAssetRecord? =
                if case .revision(let editRevision) = snapshot.editRevision {
                    record(for: snapshot.source, revision: editRevision)
                } else {
                    nil
                }
            return UploadBackupStateLookup(
                directRecord: direct,
                hasAnyRecord: direct != nil || hasAnyRecord(for: snapshot.source),
                editRecord: editRecord
            )
        }
    }

    func upsertBatch(_ records: [UploadBackupAssetRecord]) -> Bool {
        records.allSatisfy(upsert)
    }

    /// An unsupported removal keeps every record and reports failure.
    func removeRecords(for source: UploadSourceIdentity, keeping revisions: Set<UploadBackupRevision>) -> Bool {
        false
    }
}

final class MemoryBackupStateStore: UploadBackupStateTestStore, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [UploadSourceIdentity: [UploadBackupRevision: UploadBackupAssetRecord]] = [:]
    private var writesSucceed = true
    private var writes = 0
    private let removesRecords: Bool
    private let onWrite: @Sendable (UploadBackupAssetRecord) -> Void

    init(removesRecords: Bool = true, onWrite: @escaping @Sendable (UploadBackupAssetRecord) -> Void = { _ in }) {
        self.removesRecords = removesRecords
        self.onWrite = onWrite
    }

    var upsertCount: Int { lock.withLock { writes } }

    func failWrites() {
        lock.withLock { writesSucceed = false }
    }

    func record(for source: UploadSourceIdentity, revision: UploadBackupRevision) -> UploadBackupAssetRecord? {
        lock.withLock { rows[source]?[revision] }
    }

    func hasAnyRecord(for source: UploadSourceIdentity) -> Bool {
        lock.withLock { !(rows[source]?.isEmpty ?? true) }
    }

    func upsert(_ record: UploadBackupAssetRecord) -> Bool {
        let written = lock.withLock {
            guard writesSucceed else { return false }
            writes += 1
            rows[record.source, default: [:]][record.revision] = record
            return true
        }
        if written { onWrite(record) }
        return written
    }

    func removeRecords(for source: UploadSourceIdentity, keeping revisions: Set<UploadBackupRevision>) -> Bool {
        guard removesRecords else { return false }
        lock.withLock { rows[source] = rows[source]?.filter { revisions.contains($0.key) } }
        return true
    }

    func count() -> Int {
        lock.withLock { rows.values.reduce(0) { $0 + $1.count } }
    }
}

extension UploadBackupStateManifestStore {
    /// A test probe through the production batch reader. A failed read must never look like a missing record.
    func record(
        for source: UploadSourceIdentity, revision: UploadBackupRevision,
        file: StaticString = #filePath, line: UInt = #line
    ) -> UploadBackupAssetRecord? {
        let read = lookupBatch([.init(source: source, revision: revision, resourceCount: 1)])
        XCTAssertEqual(read.count, 1, file: file, line: line)
        XCTAssertEqual(read.first?.succeeded, true, "The backup state probe must succeed", file: file, line: line)
        return read.first?.directRecord
    }
}

/// A photo-library source with the primary resource.
func photoLibrarySource(_ identifier: String) -> UploadSourceIdentity {
    UploadSourceIdentity(kind: .photoLibraryAsset, identifier: identifier)
}

/// The stored record of a row that Proton refused for `rounds` rounds between `firstRoundAt` and `lastRoundAt`.
func serviceRefusalRecord(rounds: Int, firstRoundAt: Date, lastRoundAt: Date) -> String {
    BackupIssueRecord(
        kind: .remoteService, detail: "refused",
        serviceRejection: BackupServiceRejection(rounds: rounds, firstRoundAt: firstRoundAt, lastRoundAt: lastRoundAt)
    ).persistedValue
}
