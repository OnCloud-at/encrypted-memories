import CoreGraphics
import CryptoKit
import Foundation
import Observation
import SQLite3
import Synchronization
import Testing
import Vision

@testable import MLSearchAppleAdapter
@testable import MLSearchCore
@testable import PhotosCore

/// Universal lifecycle state machine: enable/download/activate/index, transactional model
/// switching, epoch isolation, crash recovery, and complete purge. Everything runs on real
/// Core components (installer, runner, in-memory or SQLite stores) with scripted transports,
/// embedders and governors; no CoreML, no network.
@Suite struct MLSmartSearchLifecycleTests {
    private final class ScriptedTransport: MLModelArtifactTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var payloads: [URL: Data]
        private var failuresRemaining: [URL: Int]
        private let failure: any Error
        private let strayFile: String?
        private(set) var downloads = 0
        private var blocksNext = false
        private let entry = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private var blocked = false
        private var release: CheckedContinuation<Void, Never>?
        private var cancelledWhileBlocked = false

        init(
            payloads: [URL: Data], failFirst: [URL: Int] = [:],
            failure: any Error = URLError(.networkConnectionLost), strayFile: String? = nil
        ) {
            self.payloads = payloads
            self.failuresRemaining = failFirst
            self.failure = failure
            self.strayFile = strayFile
        }

        func download(
            from url: URL,
            to destination: URL,
            expectedByteCount: Int64,
            progress: @escaping @Sendable (Int64, Int64?) async -> Void
        ) async throws {
            let blocks = lock.withLock {
                defer { blocksNext = false }
                return blocksNext
            }
            if blocks {
                // Like the URLSession transport, a cancelled download ends at once.
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let resumeNow = lock.withLock {
                            guard !cancelledWhileBlocked else { return true }
                            blocked = true
                            release = continuation
                            entry.continuation.yield()
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                } onCancel: {
                    let continuation = lock.withLock {
                        cancelledWhileBlocked = true
                        blocked = false
                        defer { release = nil }
                        return release
                    }
                    continuation?.resume()
                }
                try Task.checkCancellation()
            }
            let payload: Data = try lock.withLock {
                downloads += 1
                if let remaining = failuresRemaining[url], remaining > 0 {
                    failuresRemaining[url] = remaining - 1
                    throw failure
                }
                guard let data = payloads[url] else { throw URLError(.fileDoesNotExist) }
                return data
            }
            let total = Int64(payload.count)
            for step in 1...4 {
                await progress(total * Int64(step) / 4, total)
            }
            try payload.write(to: destination)
            // A file that no plan names, left in the staging tree beside the artifact.
            if let strayFile {
                try Data("stray".utf8).write(
                    to: destination.deletingLastPathComponent().appendingPathComponent(strayFile))
            }
        }

        var downloadCount: Int { lock.withLock { downloads } }

        /// Holds the next download until `releaseBlockedDownload()`.
        func blockNextDownload() { lock.withLock { blocksNext = true } }
        func waitForBlockedDownload() async { for await _ in entry.stream { break } }
        var isBlocked: Bool { lock.withLock { blocked } }
        func releaseBlockedDownload() {
            let continuation = lock.withLock {
                blocked = false
                defer { release = nil }
                return release
            }
            continuation?.resume()
        }
    }

    private actor OneShotEmbeddingBarrier {
        private var armed = false
        private var blocked = false
        private var released = false
        private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseContinuation: CheckedContinuation<Void, Never>?

        func arm() {
            armed = true
            blocked = false
            released = false
            releaseContinuation = nil
        }

        func waitIfArmed() async {
            guard armed else { return }
            armed = false
            blocked = true
            blockedWaiters.forEach { $0.resume() }
            blockedWaiters.removeAll()
            if released {
                released = false
                return
            }
            await withCheckedContinuation { releaseContinuation = $0 }
        }

        func waitUntilBlocked() async {
            if blocked { return }
            await withCheckedContinuation { blockedWaiters.append($0) }
        }

        func release() {
            released = true
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    private final class BlockingSuppressionRead: @unchecked Sendable {
        private let lock = NSLock()
        private let result: Set<PhotoUID>
        private var readContinuation: CheckedContinuation<Set<PhotoUID>, Error>?
        private var started = false
        private var cancelled = false
        private var startedWaiters: [CheckedContinuation<Void, Never>] = []
        private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []

        init(result: Set<PhotoUID>) {
            self.result = result
        }

        func read() async throws -> Set<PhotoUID> {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Set<PhotoUID>, Error>) in
                    let resumeCancelled = lock.withLock {
                        started = true
                        startedWaiters.forEach { $0.resume() }
                        startedWaiters.removeAll()
                        guard !cancelled else { return true }
                        readContinuation = continuation
                        return false
                    }
                    if resumeCancelled {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                self.cancel()
            }
        }

        func waitUntilStarted() async {
            await withCheckedContinuation { continuation in
                let alreadyStarted = lock.withLock {
                    if started { return true }
                    startedWaiters.append(continuation)
                    return false
                }
                if alreadyStarted { continuation.resume() }
            }
        }

        func waitUntilCancelled() async {
            await withCheckedContinuation { continuation in
                let alreadyCancelled = lock.withLock {
                    if cancelled { return true }
                    cancellationWaiters.append(continuation)
                    return false
                }
                if alreadyCancelled { continuation.resume() }
            }
        }

        private func cancel() {
            let continuation = lock.withLock {
                cancelled = true
                cancellationWaiters.forEach { $0.resume() }
                cancellationWaiters.removeAll()
                let continuation = readContinuation
                readContinuation = nil
                return continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    /// Embeds deterministic unit vectors and counts calls per uid.
    private final class CountingEmbedder: MLAssetEmbedder, @unchecked Sendable {
        private let lock = NSLock()
        private let barrier = OneShotEmbeddingBarrier()
        private(set) var calls: [PhotoUID: Int] = [:]
        private var delay: Duration?
        private var embeddingIndices: [PhotoUID: Int] = [:]
        private var failures: [PhotoUID: MLEmbeddingOutcome] = [:]
        private var interruptions = 0
        private var cancelledEmbeddings = 0

        func embed(uid: PhotoUID, descriptor: MLModelDescriptor) async -> MLEmbeddingOutcome {
            await withTaskCancellationHandler {
                await barrier.waitIfArmed()
            } onCancel: {
                self.lock.withLock { self.cancelledEmbeddings += 1 }
            }
            if let delay = lock.withLock({ delay }) {
                try? await Task.sleep(for: delay)
            }
            let failure: MLEmbeddingOutcome? = lock.withLock {
                calls[uid, default: 0] += 1
                if interruptions > 0 {
                    interruptions -= 1
                    return .suspended
                }
                return failures[uid]
            }
            if let failure { return failure }
            var vector = ContiguousArray<Float32>(repeating: 0, count: descriptor.embeddingDimension)
            let index =
                lock.withLock { embeddingIndices[uid] }
                ?? Int(UInt(bitPattern: uid.nodeID.hashValue) % UInt(descriptor.embeddingDimension))
            vector[index] = 1
            return .embedded(vector)
        }

        func callCount(_ uid: PhotoUID) -> Int { lock.withLock { calls[uid] ?? 0 } }
        var totalCalls: Int { lock.withLock { calls.values.reduce(0, +) } }
        var cancellationCount: Int { lock.withLock { cancelledEmbeddings } }
        func setDelay(_ value: Duration?) { lock.withLock { delay = value } }
        func interruptNext(_ count: Int) { lock.withLock { interruptions = count } }
        func setEmbeddingIndex(_ index: Int, for uid: PhotoUID) { lock.withLock { embeddingIndices[uid] = index } }
        func fail(_ uids: [PhotoUID], with outcome: MLEmbeddingOutcome) {
            lock.withLock { for uid in uids { failures[uid] = outcome } }
        }
        func blockNextEmbedding() async { await barrier.arm() }
        func waitUntilEmbeddingStarted() async { await barrier.waitUntilBlocked() }
        func releaseEmbedding() async { await barrier.release() }
    }

    private struct FixedTextEncoder: MLTextQueryEncoder {
        @TaskLocal static var unavailable = false
        func encode(text: String, descriptor: MLModelDescriptor) async throws -> ContiguousArray<Float32> {
            if Self.unavailable { throw FaceStoreError.unavailable }
            var vector = ContiguousArray<Float32>(repeating: 0, count: descriptor.embeddingDimension)
            vector[0] = 1
            return vector
        }
    }

    /// Builds real `MLSearchService` sessions over the shared store; scriptable failures.
    private final class ScriptedRuntimeProvider: MLSmartSearchRuntimeProvider, @unchecked Sendable {
        private let lock = NSLock()
        let embedder = CountingEmbedder()
        private var failNextMakeSession = false
        private var nextRuntimeFailure: MLRuntimeFailure?
        private var blockNextMakeSession = false
        private var makeSessionStarted = false
        private var releasedBlockedMakeSession = false
        private var blockedMakeSession: CheckedContinuation<Void, Never>?
        private var cancelledSessionLoads = 0
        private(set) var makeSessionAttempts = 0
        private(set) var sessionsBuilt = 0
        /// When set, `makeSession` returns this instead of a real service.
        var sessionOverride: (@Sendable (MLInstalledModel) -> any MLSmartSearchSession)?

        struct MakeSessionFailure: Error {}

        func failNext() { lock.withLock { failNextMakeSession = true } }
        func failNextRuntime(with failure: MLRuntimeFailure) {
            lock.withLock { nextRuntimeFailure = failure }
        }
        func blockNextSessionLoad() {
            lock.withLock {
                blockNextMakeSession = true
                releasedBlockedMakeSession = false
            }
        }
        func releaseBlockedSessionLoad() {
            let continuation = lock.withLock {
                releasedBlockedMakeSession = true
                let continuation = blockedMakeSession
                blockedMakeSession = nil
                return continuation
            }
            continuation?.resume()
        }
        var sessionLoadStarted: Bool { lock.withLock { makeSessionStarted } }
        var sessionLoadCancellations: Int { lock.withLock { cancelledSessionLoads } }
        var attemptCount: Int { lock.withLock { makeSessionAttempts } }
        var builtCount: Int { lock.withLock { sessionsBuilt } }

        func makeSession(
            model: MLInstalledModel,
            store: any MLIndexStore,
            shouldContinueIndexing: @escaping @Sendable () -> Bool
        ) async throws -> any MLSmartSearchSession {
            let result = lock.withLock {
                makeSessionAttempts += 1
                makeSessionStarted = true
                let fail = failNextMakeSession
                failNextMakeSession = false
                if !fail { sessionsBuilt += 1 }
                let runtimeFailure = nextRuntimeFailure
                nextRuntimeFailure = nil
                return (fail, runtimeFailure)
            }
            if result.0 { throw MakeSessionFailure() }
            if let runtimeFailure = result.1 { throw runtimeFailure }
            let shouldBlock = lock.withLock {
                if blockNextMakeSession {
                    blockNextMakeSession = false
                    return true
                }
                return false
            }
            if shouldBlock {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let resumeImmediately = lock.withLock {
                            if releasedBlockedMakeSession { return true }
                            blockedMakeSession = continuation
                            return false
                        }
                        if resumeImmediately { continuation.resume() }
                    }
                } onCancel: {
                    self.lock.withLock { self.cancelledSessionLoads += 1 }
                }
            }
            if let sessionOverride {
                return sessionOverride(model)
            }
            return MLSearchService(
                descriptor: model.entry.descriptor,
                store: store,
                assetEmbedder: embedder,
                textEncoder: FixedTextEncoder(),
                scorer: ReferenceDotProductScorer(),
                runnerConfiguration: .init(chunkSize: 8),
                shouldContinue: shouldContinueIndexing
            )
        }
    }

    private final class InMemoryStoreProvider: MLIndexStoreProvider, @unchecked Sendable {
        let store = InMemoryMLIndexStore()
        private let lock = NSLock()
        private var closes = 0
        func openStore() -> (any MLIndexStore)? { store }
        func closeStore() { lock.withLock { closes += 1 } }
        var closeCount: Int { lock.withLock { closes } }
    }

    /// File-backed state store whose saves can be scripted to fail (journal-write faults).
    private final class FlakyStateStore: MLSmartSearchStateStore, @unchecked Sendable {
        private var writeError: any Error = POSIXError(.EINTR)
        private let backing: FileMLSmartSearchStateStore
        private let lock = NSLock()
        private var failing = false
        private var failingActivationWrites = false
        private var failingWhere: (@Sendable (MLSmartSearchPersistentState) -> Bool)?

        init(layout: MLModelInstallLayout) {
            backing = FileMLSmartSearchStateStore(layout: layout)
        }

        func setFailing(_ value: Bool, error: any Error = POSIXError(.EINTR)) {
            lock.withLock {
                failing = value
                writeError = error
            }
        }
        func setFailingActivationWrites(_ value: Bool) {
            lock.withLock { failingActivationWrites = value }
        }
        func setFailing(where predicate: (@Sendable (MLSmartSearchPersistentState) -> Bool)?) {
            lock.withLock { failingWhere = predicate }
        }
        func load() throws -> MLSmartSearchPersistentState? { try backing.load() }
        func save(_ state: MLSmartSearchPersistentState) throws {
            if lock.withLock({
                failing || (failingActivationWrites && state.activatedRevision != nil)
                    || failingWhere?(state) == true
            }) {
                throw lock.withLock { writeError }
            }
            try backing.save(state)
        }
        func clear() { backing.clear() }
    }

    private final class TrackingSession: WholePassSession, @unchecked Sendable {
        let descriptor: MLModelDescriptor
        private let indexFails: Bool
        private let lock = NSLock()
        private var indexes = 0
        private var shutdowns = 0

        init(descriptor: MLModelDescriptor, indexFails: Bool = false) {
            self.descriptor = descriptor
            self.indexFails = indexFails
        }

        func index(_ assets: [PhotoUID], observer: MLIndexPassObserver) async -> MLIndexPassOutcome {
            lock.withLock { indexes += 1 }
            return MLIndexPassOutcome(
                report: MLIndexBatchReport(),
                ranToCompletion: false,
                newPermanentFailures: [],
                progress: MLIndexProgress(
                    phase: indexFails ? .failed(message: "fixture storage failure") : .idle,
                    descriptor: descriptor)
            )
        }

        func search(_ text: String, limit: Int) async throws -> MLSearchResults {
            MLSearchResults(descriptor: descriptor, queryText: text, results: [])
        }

        func releaseMemory() async {}
        func shutdown() async { lock.withLock { shutdowns += 1 } }

        var indexCount: Int { lock.withLock { indexes } }
        var shutdownCount: Int { lock.withLock { shutdowns } }
    }

    private final class FixedSemanticSession: WholePassSession, @unchecked Sendable {
        let descriptor: MLModelDescriptor
        private let permanentlyUnavailable: Set<PhotoUID>
        private let suppressionRead: BlockingSuppressionRead?
        private let duringBatch: @Sendable () -> Void

        init(
            descriptor: MLModelDescriptor,
            permanentlyUnavailable: Set<PhotoUID> = [],
            suppressionRead: BlockingSuppressionRead? = nil,
            duringBatch: @escaping @Sendable () -> Void = {}
        ) {
            self.descriptor = descriptor
            self.permanentlyUnavailable = permanentlyUnavailable
            self.suppressionRead = suppressionRead
            self.duringBatch = duringBatch
        }

        func index(_ assets: [PhotoUID], observer: MLIndexPassObserver) async -> MLIndexPassOutcome {
            let permanentFailure = permanentlyUnavailable.intersection(Set(assets)).count
            let progress = MLIndexProgress(
                phase: .completed,
                descriptor: descriptor,
                totalAssets: assets.count,
                indexed: assets.count - permanentFailure,
                permanentFailure: permanentFailure
            )
            let outcome = MLIndexPassOutcome(
                report: MLIndexBatchReport(
                    total: assets.count,
                    indexed: assets.count - permanentFailure,
                    permanentFailure: permanentFailure
                ),
                ranToCompletion: true,
                newPermanentFailures: permanentlyUnavailable.intersection(Set(assets)),
                progress: progress
            )
            observer.reportProgressUpdated(progress)
            return outcome
        }

        func permanentlyUnavailableAssetUIDs(_ assets: [PhotoUID]) async throws -> Set<PhotoUID> {
            if let suppressionRead {
                return try await suppressionRead.read()
            }
            return permanentlyUnavailable.intersection(Set(assets))
        }

        func search(_ text: String, limit: Int) async throws -> MLSearchResults {
            MLSearchResults(descriptor: descriptor, queryText: text, results: [])
        }

        func searchBatch(
            _ texts: [String], limit: Int, shouldContinue: @escaping @Sendable () -> Bool
        ) async throws -> MLSearchBatchResults {
            duringBatch()
            return MLSearchBatchResults(
                results: texts.map { MLSearchResults(descriptor: descriptor, queryText: $0, results: []) },
                scannedUIDs: MLScannedUIDMembership([]))
        }

        func releaseMemory() async {}
        func shutdown() async {}
    }

    private final class SessionRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [TrackingSession] = []

        func make(_ model: MLInstalledModel) -> TrackingSession {
            let session = TrackingSession(descriptor: model.entry.descriptor)
            lock.withLock { storage.append(session) }
            return session
        }

        var sessions: [TrackingSession] { lock.withLock { storage } }
    }

    /// Runs one armed action when a double reaches its authorization point.
    private final class InventoryChangeTrigger: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?
        func arm(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
        func fire() {
            let armed = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { action = nil }
                return action
            }
            armed?()
        }
    }

    private final class MutableAssets: @unchecked Sendable {
        @TaskLocal static var beforeRead: (@Sendable () async -> Void)?
        @TaskLocal static var queryInventory: MLAssetInventorySnapshot?
        private let lock = NSLock()
        private var inventory: MLAssetInventorySnapshot
        init(_ uids: [PhotoUID]) { inventory = .authoritative(uids) }
        var current: MLAssetInventorySnapshot { lock.withLock { inventory } }
        func set(_ new: [PhotoUID]) { lock.withLock { inventory = .authoritative(new) } }
        func setSnapshot(_ new: MLAssetInventorySnapshot) { lock.withLock { inventory = new } }
        func setHydrating(_ visible: [PhotoUID]) {
            lock.withLock {
                inventory = MLAssetInventorySnapshot(
                    uids: visible,
                    isAuthoritative: false
                )
            }
        }
        func beginHydration() { lock.withLock { inventory = .hydrating } }
    }

    private final class ToggleGovernor: MLIndexingGovernor, @unchecked Sendable {
        private let lock = NSLock()
        private var permitted = true
        func permitsIndexing() -> Bool { lock.withLock { permitted } }
        func set(_ value: Bool) { lock.withLock { permitted = value } }
    }

    private final class RecordingNativeSearch: MLNativeSearchServing, @unchecked Sendable {
        @TaskLocal static var beforeSearch: (@Sendable () -> Void)?
        private let lock = NSLock()
        private let results: [PhotoUID]
        private let permanentlyUnavailable: Set<PhotoUID>
        private let suppressionRead: BlockingSuppressionRead?
        private let deferredCount: Int
        private let unfinishedQuanta: Int
        private let releasedInputs: Int
        private let storageFailure: Bool
        private let afterProgressReport: (@Sendable () async -> Void)?
        private let beforeAuthorization: (@Sendable () -> Void)?
        private var indexedAssets: [MLPipelineAssetRevision] = []
        private var indexes = 0
        private var shutdowns = 0

        init(
            results: [PhotoUID],
            initiallyIndexed: [PhotoUID] = [],
            permanentlyUnavailable: Set<PhotoUID> = [],
            suppressionRead: BlockingSuppressionRead? = nil,
            deferredCount: Int = 0,
            unfinishedQuanta: Int = 0,
            releasedInputs: Int = 0,
            storageFailure: Bool = false,
            afterProgressReport: (@Sendable () async -> Void)? = nil,
            beforeAuthorization: (@Sendable () -> Void)? = nil
        ) {
            self.results = results
            self.deferredCount = deferredCount
            self.unfinishedQuanta = unfinishedQuanta
            self.releasedInputs = releasedInputs
            self.storageFailure = storageFailure
            self.afterProgressReport = afterProgressReport
            self.beforeAuthorization = beforeAuthorization
            self.permanentlyUnavailable = permanentlyUnavailable
            self.suppressionRead = suppressionRead
            indexedAssets = initiallyIndexed.compactMap {
                try? MLPipelineAssetRevision(
                    uid: $0,
                    sourceRevision: "uid-v1:\($0.volumeID):\($0.nodeID)"
                )
            }
        }

        func availableBackends() async -> Set<MLSearchBackend> { [.recognizedText] }

        func hasIndexedTextEntries() async -> Bool {
            lock.withLock { !indexedAssets.isEmpty }
        }

        func indexQuantum(
            assets: [MLPipelineAssetRevision],
            libraryGeneration: UInt64,
            allowsDestructiveReconciliation: Bool,
            destructiveReconciliationIsAuthorized: @escaping @Sendable () async -> Bool,
            maximumAssets: Int,
            maximumConcurrentAssets: Int,
            shouldContinue: @escaping @Sendable () -> Bool,
            observer: MLDerivedPipelineObserver
        ) async -> MLDerivedPipelinePassOutcome {
            let authorized: Bool
            if allowsDestructiveReconciliation {
                beforeAuthorization?()
                authorized = await destructiveReconciliationIsAuthorized()
            } else {
                authorized = false
            }
            return await performIndex(
                assets: assets,
                allowsDestructiveReconciliation: authorized,
                shouldContinue: shouldContinue,
                observer: observer
            )
        }

        private func performIndex(
            assets: [MLPipelineAssetRevision],
            allowsDestructiveReconciliation: Bool,
            shouldContinue: @escaping @Sendable () -> Bool,
            observer: MLDerivedPipelineObserver
        ) async -> MLDerivedPipelinePassOutcome {
            lock.withLock { indexes += 1 }
            let released = indexCount <= releasedInputs
            guard shouldContinue(), !storageFailure, !released else {
                return MLDerivedPipelinePassOutcome(
                    reason: released ? .inputReleased : storageFailure ? .storageFailure : .policySuspended,
                    progress: MLDerivedPipelineProgress(
                        total: assets.count,
                        // Another request can finish while the same input is released again.
                        completed: released ? indexCount - 1 : 0,
                        skipped: 0,
                        permanentFailure: 0,
                        retryPending: 0,
                        generation: 0
                    ),
                    interrupted: released ? assets.first?.uid : nil
                )
            }
            let visibleCount = lock.withLock {
                if allowsDestructiveReconciliation {
                    indexedAssets = assets
                } else {
                    var seen = Set(indexedAssets.map(\.uid))
                    indexedAssets.append(contentsOf: assets.filter { seen.insert($0.uid).inserted })
                }
                return indexedAssets.count
            }
            let permanentFailure = permanentlyUnavailable.intersection(Set(assets.map(\.uid))).count
            let outcome = MLDerivedPipelinePassOutcome(
                reason: indexCount <= unfinishedQuanta
                    ? .workQuantumCompleted : deferredCount > 0 ? .retryPending : .drained,
                progress: MLDerivedPipelineProgress(
                    total: visibleCount,
                    completed: max(0, visibleCount - permanentFailure - deferredCount),
                    skipped: 0,
                    permanentFailure: permanentFailure,
                    retryPending: deferredCount,
                    unavailableAssets: permanentFailure,
                    generation: 1
                )
            )
            observer.report(outcome.progress)
            if let afterProgressReport { await afterProgressReport() }
            return outcome
        }

        func search(_ text: String, scope: MLSearchScope, limit: Int) async -> [PhotoUID] {
            Self.beforeSearch?()
            return Array(results.prefix(limit))
        }

        func progress() async -> MLDerivedPipelineProgress {
            let count = lock.withLock { indexedAssets.count }
            return MLDerivedPipelineProgress(
                total: count,
                completed: count,
                skipped: 0,
                permanentFailure: 0,
                retryPending: 0,
                generation: count > 0 ? 1 : 0
            )
        }

        func unavailableAssetUIDs() async throws -> Set<PhotoUID> {
            if let suppressionRead {
                return try await suppressionRead.read()
            }
            return permanentlyUnavailable
        }

        func purge() async {}
        func shutdown() async { lock.withLock { shutdowns += 1 } }

        var indexedUIDs: [PhotoUID] { lock.withLock { indexedAssets.map(\.uid) } }
        var indexCount: Int { lock.withLock { indexes } }
        var shutdownCount: Int { lock.withLock { shutdowns } }
    }

    private actor RecordingCatalogProvider: MLModelCatalogProvider {
        private var value: MLModelCatalog
        private let cached: MLModelCatalog?
        private(set) var requestCount = 0

        init(_ value: MLModelCatalog, cached: MLModelCatalog? = nil) {
            self.value = value
            self.cached = cached
        }

        func cachedCatalog() -> MLModelCatalog? { cached }

        func replace(_ value: MLModelCatalog) { self.value = value }

        func catalog() async throws -> MLModelCatalog {
            requestCount += 1
            return value
        }
    }

    private actor FailingCatalogProvider: MLModelCatalogProvider {
        struct Failure: Error {}
        func catalog() async throws -> MLModelCatalog { throw Failure() }
    }

    private actor FailingOnceCatalogProvider: MLModelCatalogProvider {
        private let value: MLModelCatalog
        private var failed = false
        let gate: OneShotEmbeddingBarrier?
        let fails: Bool

        init(_ value: MLModelCatalog, gate: OneShotEmbeddingBarrier? = nil, fails: Bool = true) {
            self.value = value
            self.gate = gate
            self.fails = fails
        }

        func catalog() async throws -> MLModelCatalog {
            await gate?.waitIfArmed()
            guard failed || !fails else {
                failed = true
                throw FailingCatalogProvider.Failure()
            }
            return value
        }
    }

    private final class FreeSpace: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: Int64

        init(_ bytes: Int64) { self.bytes = bytes }

        var value: Int64 {
            get { lock.withLock { bytes } }
            set { lock.withLock { bytes = newValue } }
        }
    }

    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "vol1", nodeID: id) }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
    }

    /// A developer model without a hosted artifact. Smart Search enabled with it runs native analysis
    /// only, because nothing can download.
    private func localModelEntry(id: String = "local-model") -> MLModelCatalogEntry {
        MLModelCatalogEntry(
            id: MLModelID(id),
            displayName: id,
            family: "Test",
            descriptor: MLModelDescriptor(identifier: id, version: 1, embeddingDimension: 4),
            tokenizerID: "test-tokenizer",
            preprocessingID: "test-preprocessing",
            license: .mit,
            releaseTrack: .developerOnly,
            estimatedInstalledBytes: 1,
            downloadPlan: nil
        )
    }

    private func retired(_ entry: MLModelCatalogEntry) -> MLModelCatalogEntry {
        MLModelCatalogEntry(
            id: entry.id, compatibilityKey: entry.compatibilityKey, displayName: entry.displayName,
            family: entry.family, role: entry.role, capabilities: entry.capabilities,
            sourceRevision: entry.sourceRevision, descriptor: entry.descriptor, tokenizerID: entry.tokenizerID,
            preprocessingID: entry.preprocessingID, runtimeContract: entry.runtimeContract,
            relevancePolicy: entry.relevancePolicy, runtimeResourcePaths: entry.runtimeResourcePaths,
            license: entry.license, releaseTrack: entry.releaseTrack, localizedMetadata: entry.localizedMetadata,
            estimatedInstalledBytes: entry.estimatedInstalledBytes, downloadPlan: entry.downloadPlan,
            releaseQualification: entry.releaseQualification, isRetired: true)
    }

    private func downloadableEntry(
        id: String,
        payload: Data,
        track: MLModelReleaseTrack = .production,
        includeQualification: Bool = true,
        revision: String = "rev1",
        descriptorVersion: Int = 1
    ) -> (MLModelCatalogEntry, URL) {
        let url = URL(string: "https://example.test/\(id)/\(revision)/weights.bin")!
        let qualification =
            track == .production && includeQualification
            ? MLModelReleaseQualification(
                artifactRevision: revision,
                hardwareModel: "test-device",
                osVersion: "test",
                peakResidentBytes: 1,
                imageP95Milliseconds: 1,
                textP95Milliseconds: 1,
                reachedSeriousThermalState: false,
                neuralEngineExecutionVerified: true,
                passed: true
            ) : nil
        let entry = MLModelCatalogEntry(
            id: MLModelID(id),
            displayName: id,
            family: "Test",
            descriptor: MLModelDescriptor(
                identifier: id,
                version: descriptorVersion,
                embeddingDimension: 4
            ),
            tokenizerID: "test-tokenizer",
            preprocessingID: "test-preprocessing",
            license: .mit,
            releaseTrack: track,
            estimatedInstalledBytes: Int64(payload.count),
            downloadPlan: MLModelDownloadPlan(
                revision: revision,
                items: [
                    .init(
                        url: url,
                        artifact: MLModelArtifactSpec(
                            relativePath: "Model.mlmodelc/weights.bin", sha256: sha256(payload),
                            byteCount: Int64(payload.count)))
                ]),
            releaseQualification: qualification
        )
        return (entry, url)
    }

    private func descriptorDriftedEntry(
        from entry: MLModelCatalogEntry,
        version: Int,
        downloadPlan: MLModelDownloadPlan? = nil
    ) -> MLModelCatalogEntry {
        MLModelCatalogEntry(
            id: entry.id,
            compatibilityKey: entry.compatibilityKey,
            displayName: entry.displayName,
            family: entry.family,
            role: entry.role,
            capabilities: entry.capabilities,
            sourceRevision: entry.sourceRevision,
            descriptor: MLModelDescriptor(
                identifier: entry.descriptor.identifier,
                version: version,
                embeddingDimension: entry.descriptor.embeddingDimension
            ),
            tokenizerID: entry.tokenizerID,
            preprocessingID: entry.preprocessingID,
            runtimeContract: entry.runtimeContract,
            relevancePolicy: entry.relevancePolicy,
            runtimeResourcePaths: entry.runtimeResourcePaths,
            license: entry.license,
            releaseTrack: entry.releaseTrack,
            localizedMetadata: entry.localizedMetadata,
            estimatedInstalledBytes: entry.estimatedInstalledBytes,
            downloadPlan: downloadPlan,
            releaseQualification: downloadPlan == nil ? nil : entry.releaseQualification
        )
    }

    private struct Harness {
        let lifecycle: MLSmartSearchLifecycle
        let layout: MLModelInstallLayout
        let stateStore: any MLSmartSearchStateStore
        let transport: ScriptedTransport
        let provider: ScriptedRuntimeProvider
        let storeProvider: InMemoryStoreProvider
        let assets: MutableAssets
        let governor: ToggleGovernor
        let resourceCoordinator: LibraryResourceCoordinator
        let faces: FaceIndex?
    }

    /// One face at the same place in each photo.
    private struct OneFaceAnalyzer: FaceAnalyzer {
        let version: FaceAnalysisVersion
        var failing: Set<PhotoUID> = []
        var weights: URL?
        var duringAnalysis: @Sendable () async throws -> Void = {}
        var read: @Sendable (FaceAnalysisInput) async throws -> Void = { _ in }
        func faces(
            in input: FaceAnalysisInput, check: @Sendable () async throws -> Void
        ) async throws -> [DetectedFace]? {
            let uid = input.uid
            try await read(input)
            try await duringAnalysis()
            if let weights { _ = try Data(contentsOf: weights) }
            if failing.contains(uid) { throw URLError(.cannotOpenFile) }
            return [
                DetectedFace(
                    box: try MLNormalizedRect(x: 0, y: 0, width: 0.5, height: 0.5), quality: 1, vector: [1, 0, 0, 0])
            ]
        }
        func releaseMemory() async {}
    }

    private struct SuggestionCipher: MLDerivedDataCipher {
        private let key = SymmetricKey(data: Data(repeating: 42, count: 32))
        func seal(_ plaintext: Data, context: MLDerivedDataCipherContext) throws -> Data {
            try #require(
                AES.GCM.seal(plaintext, using: key, authenticating: Data(context.accountIdentifier.utf8)).combined)
        }
        func open(_ ciphertext: Data, context: MLDerivedDataCipherContext) throws -> Data {
            try AES.GCM.open(
                AES.GCM.SealedBox(combined: ciphertext), using: key,
                authenticating: Data(context.accountIdentifier.utf8))
        }
        func tokenDigest(normalizedToken: String, accountIdentifier: String, artifactNamespace: String) throws -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(normalizedToken.utf8), using: key))
        }
    }

    @Test func suggestionCacheWaitsForVerifiedActiveModel() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "cache-model", payload: payload)
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [url: payload], assets: [uid("a")],
            suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        harness.provider.blockNextSessionLoad()
        let activation = Task { await harness.lifecycle.enable(with: entry.id) }
        #expect(await waitUntil { harness.provider.sessionLoadStarted })
        #expect(await harness.lifecycle.suggestionCacheAccess() == nil)
        harness.provider.releaseBlockedSessionLoad()
        await activation.value
        await harness.lifecycle.shutdown()
    }

    @Test func disabledSearchCanPersistMetadataSuggestions() async throws {
        let harness = try makeHarness(
            catalog: .init(entries: []), payloads: [:], assets: [], suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        let lease = try #require(await harness.lifecycle.suggestionCacheAccess())
        let payload = Data("metadata-suggestions".utf8)
        try await lease.save(payload)
        #expect(await harness.lifecycle.suggestionCacheAccess()?.data == payload)
        await harness.lifecycle.shutdown()
        do {
            try await lease.save(payload)
            Issue.record("shutdown must retire metadata cache writes too")
        } catch MLSmartSearchQueryError.staleEpoch {}
    }

    @Test func nativeDeferredRetriesDoNotBlockCompletedSemanticSuggestions() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "deferred-native", payload: payload)
        let assets = [uid("a"), uid("b"), uid("c")]
        let progressDelivery = OneShotEmbeddingBarrier()
        await progressDelivery.arm()
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [url: payload], assets: assets,
            nativeSearch: RecordingNativeSearch(
                results: [], deferredCount: 1,
                afterProgressReport: { await progressDelivery.waitIfArmed() }))
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        harness.governor.set(false)
        await harness.lifecycle.start()
        let stream = await harness.lifecycle.snapshots()
        await harness.lifecycle.enable(with: entry.id)
        let terminal = await withTaskGroup(of: MLSmartSearchSnapshot?.self) { group in
            group.addTask {
                var governorOpened = false
                var nativeProgressDelivered = false
                for await snapshot in stream {
                    guard snapshot.isEnabled, snapshot.selectedModelID == entry.id else { continue }
                    // This fresh fixture publishes waiting after model preparation. Keep the
                    // native-only startup pass from satisfying the test before semantic indexing.
                    if !governorOpened, case .waiting = snapshot.phase {
                        governorOpened = true
                        harness.governor.set(true)
                        await harness.lifecycle.noteConditionsChanged()
                    }
                    // Keep the native pass alive until its admitted progress has actually arrived.
                    if !nativeProgressDelivered, case .indexing(let progress) = snapshot.indexingState,
                        progress.deferredWorkUnits > 0
                    {
                        nativeProgressDelivered = true
                        await progressDelivery.release()
                    }
                    guard nativeProgressDelivered else { continue }
                    switch snapshot.phase {
                    case .ready(let coverage), .waiting(let coverage):
                        if coverage.total == assets.count, coverage.isComplete { return snapshot }
                    default: break
                    }
                }
                return nil
            }
            group.addTask {
                do { try await Task.sleep(for: .seconds(300)) } catch { return nil }
                await progressDelivery.release()
                return nil
            }
            let snapshot = await group.next() ?? nil
            group.cancelAll()
            return snapshot
        }
        let current = await harness.lifecycle.currentSnapshot()
        let indexedCount = await harness.lifecycle.semanticIndexedAssetCount()
        await progressDelivery.release()
        await harness.lifecycle.shutdown()
        let snapshot = try #require(terminal, "the completed semantic pass must publish its state")
        #expect(indexedCount == assets.count)
        for state in [snapshot, current] {
            #expect(state.permitsAutomaticSuggestionGeneration)
            #expect(state.isVisualIndexComplete)
            if case .waiting(let progress) = state.indexingState {
                #expect(progress.deferredWorkUnits == 1)
                #expect(!progress.isComplete, "a deferred retry is not falsely reported as indexed")
            } else {
                Issue.record("deferred native work must remain waiting")
            }
        }
    }

    @Test(arguments: ["shutdown", "purge", "modelSwitch", "indexChange"])
    func suggestionCacheLeaseCannotOutliveItsState(_ retirement: String) async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "cache-a", payload: payload)
        let (other, otherURL) = downloadableEntry(id: "cache-b", payload: payload)
        let harness = try makeHarness(
            catalog: .init(entries: [entry, other]), payloads: [url: payload, otherURL: payload], assets: [uid("a")],
            suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        for _ in 0..<200 where await harness.lifecycle.semanticIndexedAssetCount() == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await harness.lifecycle.semanticIndexedAssetCount() == 1)
        let lease = try #require(await harness.lifecycle.suggestionCacheAccess())
        let original = Data("completed-cache".utf8)
        #expect(await lease.isCurrent())
        try await lease.save(original)
        #expect(await harness.lifecycle.suggestionCacheAccess()?.data == original)
        let session = try #require(await harness.lifecycle.currentSnapshot().visualSession)
        switch retirement {
        case "shutdown": await harness.lifecycle.shutdown()
        case "purge": await harness.lifecycle.disableAndPurge()
        case "modelSwitch": await harness.lifecycle.select(other.id)
        default:
            harness.storeProvider.store.upsert([
                MLEmbeddingRecord(uid: uid("new"), descriptor: entry.descriptor, vector: [1, 0, 0, 0])
            ])
        }
        do {
            #expect(await !lease.isCurrent(), "retired read authority must not restore a stale snapshot")
            try await lease.save(Data("stale".utf8))
            Issue.record("retired cache lease wrote after \(retirement)")
        } catch MLSmartSearchQueryError.staleEpoch {}
        let current = await harness.lifecycle.currentSnapshot().visualSession
        #expect((current == session) == (retirement == "indexChange"), "an ended search session keeps no answer")
        if ["purge", "modelSwitch"].contains(retirement) {
            #expect(
                !FileManager.default.fileExists(
                    atPath: harness.layout.rootDirectory.appendingPathComponent("suggestions-v1.enc").path))
        }
        await harness.lifecycle.shutdown()
    }

    #if DEBUG
        /// The saved rows of a cold start wait for the saved state only: neither for a model session nor for the start.
        /// A lease for a write does not read the record.
        @Test func firstPaintRowsNeedTheSavedStateButNoModel() async throws {
            let payload = Data("model".utf8)
            let (entry, url) = downloadableEntry(id: "first-paint-model", payload: payload)
            let harness = try makeHarness(
                catalog: .init(entries: [entry]), payloads: [url: payload], assets: [uid("a")],
                suggestionCacheEnabled: true)
            defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
            let (waiting, waiter) = AsyncStream<Void>.makeStream()
            await harness.lifecycle.onStateRestoreWaiterForTesting { waiter.yield() }
            let early = Task { await harness.lifecycle.firstPaintAccess() }
            var waits = waiting.makeAsyncIterator()
            _ = await waits.next()
            await harness.lifecycle.start()
            let lease = try #require(await early.value, "a read before the start waits for the saved state")
            try await lease.save(Data("rows".utf8))
            #expect(await harness.lifecycle.firstPaintAccess(readsRecord: false)?.data == nil)
            harness.provider.blockNextSessionLoad()
            let updates = await harness.lifecycle.snapshots()
            let activation = Task { await harness.lifecycle.enable(with: entry.id) }
            for await snapshot in updates {
                if case .preparingModel = snapshot.phase { break }
            }
            #expect(await harness.lifecycle.suggestionCacheAccess() == nil, "the full snapshot waits for the model")
            #expect(await harness.lifecycle.firstPaintAccess()?.data == Data("rows".utf8))
            harness.provider.releaseBlockedSessionLoad()
            await activation.value
            await harness.lifecycle.shutdown()
        }
    #endif

    @Test func aCorruptSavedStateKeepsTheSavedRowsClosed() async throws {
        let harness = try makeHarness(
            catalog: .init(entries: []), payloads: [:], assets: [], suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        try Data("not-json".utf8).write(to: harness.layout.stateFileURL)
        await harness.lifecycle.start()
        #expect(await harness.lifecycle.firstPaintAccess() == nil)
        await harness.lifecycle.shutdown()
    }

    /// A lease names the search state that it was granted for. After Smart Search was turned on it cannot write.
    @Test func aLeaseOfAnEarlierSearchStateCannotWrite() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "first-paint-state", payload: payload)
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [url: payload], assets: [uid("a")],
            suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        let lease = try #require(await harness.lifecycle.firstPaintAccess(readsRecord: false))
        #expect(lease.state.isEnabled == false)
        await harness.lifecycle.enable(with: entry.id)
        #expect(await !lease.isCurrent())
        do {
            try await lease.save(Data("rows of Smart Search off".utf8))
            Issue.record("a lease of an earlier search state wrote saved rows")
        } catch MLSmartSearchQueryError.staleEpoch {}
        await harness.lifecycle.shutdown()
    }

    /// Saved concept rows passed the sensitive-photo check of their model revision. A new revision of the same
    /// model retires their record and every lease for it.
    @Test func aNewModelRevisionRetiresTheSavedRows() async throws {
        let payloadV1 = Data("model-v1".utf8)
        let payloadV2 = Data("model-v2".utf8)
        let (entryV1, urlV1) = downloadableEntry(id: "model", payload: payloadV1, revision: "rev1")
        let (entryV2, urlV2) = downloadableEntry(id: "model", payload: payloadV2, revision: "rev2")
        let catalogProvider = RecordingCatalogProvider(MLModelCatalog(entries: [entryV1]))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryV1]), payloads: [urlV1: payloadV1, urlV2: payloadV2],
            assets: [uid("asset")], catalogProvider: catalogProvider, catalogRefreshInterval: .zero,
            suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryV1.id)
        let updates = await harness.lifecycle.snapshots()
        for await snapshot in updates {
            if case .ready(let coverage) = snapshot.phase, coverage.isComplete, coverage.total == 1 { break }
        }
        let lease = try #require(await harness.lifecycle.firstPaintAccess())
        #expect(lease.state.activatedRevision == "rev1")
        #expect(lease.state.activatedDescriptor == entryV1.descriptor)
        try await lease.save(Data("rows".utf8))
        await catalogProvider.replace(MLModelCatalog(entries: [entryV2]))
        await harness.lifecycle.noteConditionsChanged()
        for await snapshot in updates {
            if case .ready(let coverage) = snapshot.phase, coverage.isComplete,
                await harness.lifecycle.firstPaintAccess(readsRecord: false)?.state.activatedRevision == "rev2"
            {
                break
            }
        }
        #expect(await !lease.isCurrent())
        let current = await harness.lifecycle.firstPaintAccess(readsRecord: false)
        #expect(current?.state.activatedDescriptor == entryV2.descriptor)
        #expect(
            !FileManager.default.fileExists(
                atPath: harness.layout.rootDirectory.appendingPathComponent("suggestions-first-paint-v1.enc").path))
        await harness.lifecycle.shutdown()
    }

    /// A new descriptor with the same model and the same revision is another search state: an earlier lease ends.
    @Test func aDescriptorChangeAloneEndsEarlierLeases() async throws {
        let payload = Data("model".utf8)
        let (entryV1, urlV1) = downloadableEntry(id: "model", payload: payload, revision: "rev1", descriptorVersion: 1)
        let (entryV2, _) = downloadableEntry(id: "model", payload: payload, revision: "rev1", descriptorVersion: 2)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-lifecycle-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeHarness(
            catalog: .init(entries: [entryV1]), payloads: [urlV1: payload], assets: [uid("a")], root: root,
            suggestionCacheEnabled: true)
        await first.lifecycle.start()
        await first.lifecycle.enable(with: entryV1.id)
        let updates = await first.lifecycle.snapshots()
        for await snapshot in updates {
            if case .ready(let coverage) = snapshot.phase, coverage.isComplete { break }
        }
        let lease = try #require(await first.lifecycle.firstPaintAccess())
        try await lease.save(Data("rows".utf8))
        await first.lifecycle.shutdown()

        // The next launch finds the same model and revision with another descriptor.
        let second = try makeHarness(
            catalog: .init(entries: [entryV2]), payloads: [urlV1: payload], assets: [uid("a")], root: root,
            suggestionCacheEnabled: true)
        let early = Task { await second.lifecycle.firstPaintAccess(readsRecord: false) }
        await second.lifecycle.start()
        let before = try #require(await early.value)
        let restarted = await second.lifecycle.snapshots()
        for await snapshot in restarted {
            if case .ready(let coverage) = snapshot.phase, coverage.isComplete { break }
        }
        let after = try #require(await second.lifecycle.firstPaintAccess(readsRecord: false))
        #expect(before.state.activatedRevision == after.state.activatedRevision, "only the descriptor differs")
        #expect(before.state != after.state)
        #expect(await !before.isCurrent())
        #expect(after.state.activatedDescriptor == entryV2.descriptor)
        await second.lifecycle.shutdown()
    }

    /// A switch to another model and back to the first one, on the same revision, makes the search state equal
    /// again. A lease of the first stay stays retired.
    @Test func aSwitchAndBackKeepsEarlierLeasesRetired() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "first-paint-a", payload: payload)
        let (other, otherURL) = downloadableEntry(id: "first-paint-b", payload: payload)
        let harness = try makeHarness(
            catalog: .init(entries: [entry, other]), payloads: [url: payload, otherURL: payload], assets: [uid("a")],
            suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        let lease = try #require(await harness.lifecycle.firstPaintAccess())
        await harness.lifecycle.select(other.id)
        await harness.lifecycle.select(entry.id)
        let back = try #require(await harness.lifecycle.firstPaintAccess(readsRecord: false))
        #expect(back.state.selectedModelID == lease.state.selectedModelID)
        #expect(await !lease.isCurrent())
        #expect(await back.isCurrent())
        await harness.lifecycle.shutdown()
    }

    /// A purge whose journal could not be written leaves the files on disk. Its saved rows stay closed.
    @MainActor @Test func anUnfinishedPurgeKeepsTheSavedRowsClosed() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-lifecycle-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let flaky = FlakyStateStore(layout: MLModelInstallLayout(rootDirectory: root))
        let harness = try makeHarness(
            catalog: .init(entries: []), payloads: [:], assets: [], root: root, stateStoreOverride: flaky,
            suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        @MainActor final class Requests: BackgroundWindowRequesting {
            var pending = false
            func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?) {
                if kind == .smartSearch { pending = true }
            }
            func cancel(_ kind: BackgroundWindowKind) {
                if kind == .smartSearch { pending = false }
            }
            func submissionsEnded(outcome: BackgroundWindowOutcome) async {}
            func backupEnded(_ kind: BackgroundWindowKind, outcome: BackgroundWindowOutcome) async {}
        }
        let scheduler = BackgroundWorkScheduler(runtimeState: LibraryRuntimeState())
        let requests = Requests()
        scheduler.requester = requests
        let controller = MLSmartSearchController(lifecycle: harness.lifecycle, backgroundScheduler: scheduler)
        scheduler.accountStarted([
            BackgroundWorkUnit(
                .searchIndex,
                requests: { [weak controller] in
                    controller?.needsBackgroundWindow == true ? [.smartSearch: .distantPast] : [:]
                }, state: { _ in .idle }, run: { _ in .notNeeded })
        ])
        func demandChanged() -> AsyncStream<Void> {
            AsyncStream<Void> { end in
                withObservationTracking {
                    _ = controller.needsBackgroundWindow
                } onChange: {
                    end.finish()
                }
            }
        }
        #expect(requests.pending)
        let restored = demandChanged()
        await harness.lifecycle.start()
        for await _ in restored {}
        #expect(!requests.pending, "confirmed off cancels the startup request")
        let lease = try #require(await harness.lifecycle.firstPaintAccess())
        try await lease.save(Data("rows".utf8))
        flaky.setFailing(true)
        let failedPurge = demandChanged()
        await harness.lifecycle.disableAndPurge()
        #expect(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("suggestions-first-paint-v1.enc").path))
        #expect(await harness.lifecycle.firstPaintAccess() == nil)
        let windows = MLSmartSearchExecutionWindows(lifecycle: harness.lifecycle, isForeground: false)
        #expect(await windows.runWindow() == .notNeeded)
        for await _ in failedPurge {}
        #expect(await controller.lifecycleActor.restoredEnablement == nil, "a pending purge keeps its next window")
        #expect(requests.pending)
        flaky.setFailing(false)
        let finishedPurge = demandChanged()
        await harness.lifecycle.retry()
        for await _ in finishedPurge {}
        #expect(!requests.pending, "turning search off cancels its request when the purge finishes")
        await harness.lifecycle.shutdown()
    }

    @Test(arguments: ["shutdown", "purge", "purgeWhileOff", "modelSwitch"])
    func firstPaintRowsCannotOutliveTheirState(_ retirement: String) async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "first-paint-a", payload: payload)
        let (other, otherURL) = downloadableEntry(id: "first-paint-b", payload: payload)
        let harness = try makeHarness(
            catalog: .init(entries: [entry, other]), payloads: [url: payload, otherURL: payload], assets: [uid("a")],
            suggestionCacheEnabled: true)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        // A purge while Smart Search is off keeps the search state the same.
        if retirement != "purgeWhileOff" { await harness.lifecycle.enable(with: entry.id) }
        let lease = try #require(await harness.lifecycle.firstPaintAccess())
        try await lease.save(Data("rows".utf8))
        #expect(await harness.lifecycle.firstPaintAccess()?.data == Data("rows".utf8))
        switch retirement {
        case "shutdown": await harness.lifecycle.shutdown()
        case "purge", "purgeWhileOff": await harness.lifecycle.disableAndPurge()
        default: await harness.lifecycle.select(other.id)
        }
        #expect(await !lease.isCurrent())
        do {
            try await lease.save(Data("stale".utf8))
            Issue.record("a retired lease wrote saved rows after \(retirement)")
        } catch MLSmartSearchQueryError.staleEpoch {}
        #expect(await harness.lifecycle.firstPaintAccess()?.data == nil)
        #expect(
            !FileManager.default.fileExists(
                atPath: harness.layout.rootDirectory.appendingPathComponent("suggestions-first-paint-v1.enc").path)
                || retirement == "shutdown")
        await harness.lifecycle.shutdown()
    }

    @Test(arguments: [false, true]) func changedInventoryRevisionRejectsInFlightSuggestionEvidence(
        hydrating: Bool
    ) async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "batch-revision", payload: payload)
        let initial = uid("initial")
        let added = uid("added")
        let harness = try makeHarness(catalog: .init(entries: [entry]), payloads: [url: payload], assets: [initial])
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let assets = harness.assets
        assets.setSnapshot(.init(uids: [initial], isAuthoritative: true, sourceRevision: 1))
        harness.provider.sessionOverride = { model in
            FixedSemanticSession(descriptor: model.entry.descriptor) {
                if !hydrating {
                    assets.setSnapshot(.init(uids: [initial, added], isAuthoritative: true, sourceRevision: 2))
                }
            }
        }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        for _ in 0..<200 where await harness.lifecycle.semanticIndexedAssetCount() == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await harness.lifecycle.semanticIndexedAssetCount() == 1)
        if hydrating { assets.beginHydration() }
        do {
            _ = try await harness.lifecycle.searchSuggestionEvidence()
            Issue.record("A scan of the prior source revision must not become evidence for new inventory")
        } catch MLSmartSearchQueryError.staleEpoch {}
        await harness.lifecycle.shutdown()
    }

    private func makeHarness(
        catalog: MLModelCatalog,
        payloads: [URL: Data],
        assets: [PhotoUID],
        failFirst: [URL: Int] = [:],
        allowsDeveloperModels: Bool = true,
        root: URL? = nil,
        retryDelay: Duration = .seconds(60),
        retryNow: MLSmartSearchLifecycle.Configuration.RetryTime? = nil,
        closedGateRecheckDelay: Duration = .seconds(1),
        stateStoreOverride: (any MLSmartSearchStateStore)? = nil,
        storeProviderOverride: InMemoryStoreProvider? = nil,
        transportOverride: ScriptedTransport? = nil,
        catalogProvider: (any MLModelCatalogProvider)? = nil,
        nativeSearch: RecordingNativeSearch? = nil,
        nativeSearchFactoryOverride: (@Sendable () async -> (any MLNativeSearchServing)?)? = nil,
        advertisedNativeSearchBackends: Set<MLSearchBackend> = [],
        runtime: LibraryRuntimeState = LibraryRuntimeState(),
        resourceCoordinator: LibraryResourceCoordinator? = nil,
        featureAvailability: AppFeatureAvailability = .available,
        indexingCapacityProfile: MLIndexingCapacityProfile = .constrained,
        nativeAnalysisQuantumAssets: Int = 32,
        catalogRefreshInterval: Duration = .seconds(15 * 60),
        suggestionCacheEnabled: Bool = false,
        freeSpace: FreeSpace? = nil,
        releaseDerivedResources: @escaping @Sendable () async -> Void = {},
        restBetweenFaceSweeps: Duration = .zero,
        permitsFaceDownload: @escaping @Sendable () -> Bool = { true },
        makeFaceAnalyzer: (@Sendable (MLInstalledModel) async throws -> any FaceAnalyzer)? = nil
    ) throws -> Harness {
        let rootDir =
            root
            ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-lifecycle-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let layout = MLModelInstallLayout(rootDirectory: rootDir)
        let transport = transportOverride ?? ScriptedTransport(payloads: payloads, failFirst: failFirst)
        let provider = ScriptedRuntimeProvider()
        let storeProvider = storeProviderOverride ?? InMemoryStoreProvider()
        let mutableAssets = MutableAssets(assets)
        let governor = ToggleGovernor()
        let resourceCoordinator =
            resourceCoordinator
            ?? LibraryResourceCoordinator(runtimeState: runtime)
        let stateStore = stateStoreOverride ?? FileMLSmartSearchStateStore(layout: layout)
        let nativeSearchFactory: (@Sendable () async -> (any MLNativeSearchServing)?)?
        if let nativeSearchFactoryOverride {
            nativeSearchFactory = nativeSearchFactoryOverride
        } else if let nativeSearch {
            nativeSearchFactory = { nativeSearch }
        } else {
            nativeSearchFactory = nil
        }
        let installer = MLModelInstaller(
            layout: layout, transport: transport, availableCapacity: { _ in freeSpace?.value })
        let faces = makeFaceAnalyzer.map { makeAnalyzer in
            FaceIndex(
                layout: layout, installer: installer, retryDelay: .zero, restBetweenSweeps: restBetweenFaceSweeps,
                runtime: runtime, clock: retryNow ?? { .now },
                permitsDownload: permitsFaceDownload,
                makeStore: {
                    SQLiteFaceStore(
                        url: layout.faceDatabaseURL, accountIdentifier: "fixture", cipher: TestDerivedCipher(key: 1))
                }, makeAnalyzer: makeAnalyzer)
        }
        var configuration = MLSmartSearchLifecycle.Configuration(
            indexRetryDelay: retryDelay, closedGateRecheckDelay: closedGateRecheckDelay,
            nativeAnalysisQuantumAssets: nativeAnalysisQuantumAssets, catalogRefreshInterval: catalogRefreshInterval)
        if let retryNow { configuration.retryNow = retryNow }
        let lifecycle = MLSmartSearchLifecycle(
            dependencies: .init(
                catalog: catalog,
                catalogProvider: catalogProvider,
                layout: layout,
                stateStore: stateStore,
                installer: installer,
                storeProvider: storeProvider,
                runtimeProvider: provider,
                assetsProvider: {
                    await MutableAssets.beforeRead?()
                    return MutableAssets.queryInventory ?? mutableAssets.current
                },
                nativeSearchFactory: nativeSearchFactory,
                advertisedNativeSearchBackends: advertisedNativeSearchBackends,
                governor: governor,
                runtime: runtime,
                resourceCoordinator: resourceCoordinator,
                allowsDeveloperModels: allowsDeveloperModels,
                featureAvailability: featureAvailability,
                indexingCapacityProfile: indexingCapacityProfile,
                releaseDerivedResources: releaseDerivedResources,
                suggestionCache: suggestionCacheEnabled
                    ? MLSearchSuggestionCache(layout: layout, accountIdentifier: "fixture", cipher: SuggestionCipher())
                    : nil,
                faces: faces
            ),
            configuration: configuration
        )
        return Harness(
            lifecycle: lifecycle,
            layout: layout,
            stateStore: stateStore,
            transport: transport,
            provider: provider,
            storeProvider: storeProvider,
            assets: mutableAssets,
            governor: governor,
            resourceCoordinator: resourceCoordinator,
            faces: faces
        )
    }

    /// Polls a condition for a wall-clock budget. The default is generous on purpose: a shared CI runner
    /// needs longer for the same indexing work than a developer Mac, and a short budget turns a slow machine
    /// into a red build. A wrong condition still fails; it only fails later.
    @discardableResult
    private func waitUntil(
        timeout: Duration = .seconds(30),
        _ predicate: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await predicate()
    }

    private func waitForCompleteIndex(_ harness: Harness, total: Int) async -> Bool {
        await waitUntil {
            let snapshot = await harness.lifecycle.currentSnapshot()
            if case .ready(let coverage) = snapshot.phase {
                return coverage.isComplete && coverage.total == total
            }
            return false
        }
    }

    @Test func unavailableFeatureNeverStartsOrEnables() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [url: payload], assets: [uid("a")],
            featureAvailability: .unavailable
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(!snapshot.isSupported)
        #expect(snapshot.phase == .disabled)
        #expect(!snapshot.isEnabled)
        #expect(harness.provider.builtCount == 0)
        #expect(harness.transport.downloadCount == 0)
    }

    @Test func switchingOnStartsTheRecommendedModelWithoutAChoice() async throws {
        let small = Data("small".utf8)
        let large = Data("the-larger-model".utf8)
        let (smallEntry, smallURL) = downloadableEntry(id: "small", payload: small)
        let (largeEntry, largeURL) = downloadableEntry(id: "large", payload: large)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: []),
            payloads: [smallURL: small, largeURL: large],
            assets: [uid("asset")],
            catalogProvider: RecordingCatalogProvider(MLModelCatalog(entries: [largeEntry, smallEntry]))
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        let accepted = await harness.lifecycle.enableRecommended(preferredLanguages: ["en-US"], intent: 1)
        #expect(accepted)
        await harness.lifecycle.awaitRecommendedStart()

        let stored = try #require(try harness.stateStore.load())
        #expect(stored.isEnabled)
        #expect(stored.selectedModelID == smallEntry.id, "English speakers get the smallest model, unasked")
        #expect(await waitForCompleteIndex(harness, total: 1))
        #expect(harness.transport.downloadCount == 1)
        #expect(!(await harness.lifecycle.currentSnapshot().isStartPending))

        // The saved choice must also start after a relaunch before the first network path arrives.
        let runtime = LibraryRuntimeState.makeProcessState()
        let pending = try makeHarness(
            catalog: .init(entries: [smallEntry]), payloads: [smallURL: small], assets: [uid("asset")],
            runtime: runtime)
        defer { try? FileManager.default.removeItem(at: pending.layout.rootDirectory) }
        try pending.stateStore.save(.init(isEnabled: true, selectedModelID: smallEntry.id))
        await pending.lifecycle.start()
        #expect(await pending.lifecycle.currentSnapshot().phase == .notInstalled(downloadable: true))
        #expect(pending.transport.downloadCount == 0)

        let gate = AppleSmartSearchWorkGate(visibleMediaDemandActive: { false }, runtimeState: runtime)
        // In the background a download still waits for an unrestricted network.
        runtime.update {
            $0.executionOpportunity = .backgroundPermitted
            $0.backgroundTurns = [.searchIndex]
        }
        for path in [
            LibraryNetworkState(isConstrained: true, usedInterfaces: [.wifi]),
            .init(isExpensive: true, usedInterfaces: [.wifi]),
        ] {
            runtime.update { $0.network = path }
            #expect(gate.permitsIndexing() && !gate.permitsAutomaticDownload())
            await pending.lifecycle.noteConditionsChanged()
            #expect(pending.transport.downloadCount == 0)
        }
        runtime.update {
            $0.executionOpportunity = .foregroundActive
            $0.network = .undetermined
        }
        await pending.lifecycle.noteConditionsChanged()
        #expect(pending.transport.downloadCount == 0)
        let wakes = AsyncStream<Void>.makeStream()
        let observer = gate.setIndexingWake(
            updates: {
                // The path changes between reading the baseline and subscribing to the current value.
                runtime.update { $0.network = .init(isConstrained: true, isExpensive: true) }
                return AsyncStream {
                    $0.yield(runtime.snapshot())
                    $0.finish()
                }
            }, { wakes.continuation.yield(()) })
        await observer.value
        wakes.continuation.finish()
        for await _ in wakes.stream { await pending.lifecycle.noteConditionsChanged() }
        try #require(pending.transport.downloadCount == 1)
        #expect(await pending.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(try await pending.lifecycle.searchUIDs("receipt", scope: .semantic) == [uid("asset")])
        await pending.lifecycle.shutdown()
    }

    @Test func aDownloadStoppedByLeavingTheAppResumesOnMobileData() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "mobile-model", payload: payload)
        let runtime = LibraryRuntimeState()
        runtime.update { $0.network = .init(isConstrained: true, isExpensive: true) }
        // The transport ends a range that the app may no longer load with a cancellation.
        let transport = ScriptedTransport(payloads: [url: payload], failFirst: [url: 1], failure: CancellationError())
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [:], assets: [uid("asset")], transportOverride: transport,
            runtime: runtime)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(await harness.lifecycle.currentSnapshot().phase == .notInstalled(downloadable: true))
        await harness.lifecycle.setIndexingExecutionAllowed(false)
        await harness.lifecycle.setIndexingExecutionAllowed(true)
        #expect(transport.downloadCount == 2)
        await harness.lifecycle.shutdown()
    }

    @Test func aRevisionThatFailsVerificationIsFetchedOnce() async throws {
        let payload = Data("model".utf8)
        let (first, firstURL) = downloadableEntry(id: "checked-model", payload: payload, revision: "rev1")
        let (second, secondURL) = downloadableEntry(id: "checked-model", payload: payload, revision: "rev2")
        let (third, thirdURL) = downloadableEntry(id: "checked-model", payload: payload, revision: "rev3")
        let damaged = Data("damaged".utf8)
        let catalogProvider = RecordingCatalogProvider(.init(entries: [first]))
        let harness = try makeHarness(
            catalog: .init(entries: [first]), payloads: [firstURL: damaged, secondURL: payload, thirdURL: damaged],
            assets: [uid("asset")], catalogProvider: catalogProvider, catalogRefreshInterval: .zero)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        /// Two catalog fetches and a return to the app.
        func comeBack() async {
            await harness.lifecycle.noteConditionsChanged()
            await harness.lifecycle.noteConditionsChanged()
            await harness.lifecycle.setIndexingExecutionAllowed(false)
            await harness.lifecycle.setIndexingExecutionAllowed(true)
        }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: first.id)
        await comeBack()
        #expect(harness.transport.downloadCount == 1)

        await catalogProvider.replace(.init(entries: [second]))
        await harness.lifecycle.noteConditionsChanged()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(try harness.stateStore.load()?.activatedRevision == "rev2")

        await catalogProvider.replace(.init(entries: [third]))
        await comeBack()
        #expect(harness.transport.downloadCount == 3)
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .semantic) == [uid("asset")])
        await harness.lifecycle.shutdown()
    }

    @Test func aDamagedDownloadKeepsItsRetryAfterTheConnectionReturns() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "damaged-model", payload: payload)
        let runtime = LibraryRuntimeState()
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [url: Data("damaged".utf8)], assets: [uid("asset")],
            runtime: runtime)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        // The first wake also takes the catalog fetch that is due.
        await harness.lifecycle.noteConditionsChanged()
        let published = await harness.lifecycle.snapshots()
        for reachable in [false, true] {
            runtime.update { $0.network = .init(isReachable: reachable) }
            await harness.lifecycle.noteConditionsChanged()
        }
        #expect(harness.transport.downloadCount == 1)
        await harness.lifecycle.shutdown()
        var offered: [Bool] = []
        for await snapshot in published { offered.append(snapshot.canRetry) }
        #expect(offered.prefix(3) == [true, false, true], "Offline, then the retry is back")
    }

    private func faceEntry(payload: Data, revision: String = "rev1") -> (MLModelCatalogEntry, URL) {
        let (model, url) = downloadableEntry(id: "face-model", payload: payload, revision: revision)
        return (
            MLModelCatalogEntry(
                id: model.id, displayName: "", family: "", role: .regionEmbedder, capabilities: [.regionEmbedding],
                descriptor: model.descriptor, tokenizerID: "none", preprocessingID: "", license: .apache2,
                releaseTrack: .production, estimatedInstalledBytes: 1, downloadPlan: model.downloadPlan), url
        )
    }

    @Test(arguments: [false, true])
    func removingARestorablePhotoFromTheActiveInventoryKeepsItsManualPerson(separated: Bool) async throws {
        let photo = uid("restored")
        let other = uid("active")
        let (entry, _) = faceEntry(payload: Data("model".utf8))
        let version = FaceAnalysisVersion(detectorRevision: "r", model: entry.descriptor)
        let analyzer = OneFaceAnalyzer(version: version)
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [:], assets: [photo, other],
            makeFaceAnalyzer: { _ in analyzer })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let index = try #require(harness.faces)
        index.access.enable()
        await index.open()
        let store = try #require(await index.store)
        let detected = try #require(try await analyzer.faces(in: index.access.previews.begin(photo), check: {}))
        let otherFaces =
            separated
            ? detected : detected.map { DetectedFace(box: $0.box, quality: $0.quality, vector: [0, 1, 0, 0]) }
        let members: Set<PhotoUID> = [photo, other]
        try store.replaceFaces(
            [FaceAnalysis(uid: photo, faces: detected), FaceAnalysis(uid: other, faces: otherFaces)],
            version: version)
        if separated {
            let group = try #require(try store.persons(minimumPhotos: 1).first)
            try store.apply(.separate(group, [photo]), in: members)
        }
        let marked = try #require(try store.persons(minimumPhotos: 1).first { $0.visiblePhotoUIDs == [photo] })
        try store.apply(.update(marked, [.name("Mila")]), in: members)

        let absent = MLAssetInventorySnapshot.authoritative([other])
        let beforeCleanup = try store.persons(minimumPhotos: 1, in: [other], matching: marked.id).first
        #expect(beforeCleanup?.visiblePhotoUIDs.isEmpty == true && beforeCleanup?.cover == nil)
        #expect(try store.analyzedPhotos(version: version) == members)
        await index.removeMissingPhotos(from: absent, library: 1) { absent }
        let inactive = try store.persons(minimumPhotos: 1, in: [other], matching: marked.id).first
        #expect((inactive?.visiblePhotoUIDs ?? []).isEmpty)

        let revision = MLNameRevision()
        let cached = try store.directory(in: [other], revision: revision)
        await index.removeMissingPhotos(from: absent, library: 2) { absent }
        #expect(try store.directory(in: [other], revision: revision).id == cached.id)
        let beforeAnalysis = try store.persons(minimumPhotos: 1, in: members, matching: marked.id).first
        #expect(beforeAnalysis?.visiblePhotoUIDs.isEmpty == true && beforeAnalysis?.details.name == "Mila")
        #expect(try store.analyzedPhotos(version: version) == [other])
        try store.replaceFaces([FaceAnalysis(uid: photo, faces: detected)], version: version)
        let restored = try store.persons(minimumPhotos: 1, in: members, matching: marked.id).first
        #expect(restored?.details.name == "Mila")
        #expect(restored?.visiblePhotoUIDs == [photo])

        // Active inventory can lag a restore from another device. A superseded removal cannot clear the marker.
        let active = MLAssetInventorySnapshot.authoritative([photo, other])
        await index.removeMissingPhotos(from: absent, library: 3) { active }
        #expect(try store.analyzedPhotos(version: version) == members)
        await index.removeMissingPhotos(from: absent, library: 3) { absent }
        #expect(try store.faces(in: photo).isEmpty)
        #expect(try store.analyzedPhotos(version: version) == [other])
        try store.replaceFaces([FaceAnalysis(uid: photo, faces: detected)], version: version)
        #expect(
            try store.persons(minimumPhotos: 1, in: members, matching: marked.id).first?.visiblePhotoUIDs == [photo])
        let initial = MLSmartSearchLifecycle.Configuration().retryNow()
        func refuseCleanup(after elapsed: Duration = .zero) async {
            await TestDerivedCipher.$beforeOpen.withValue(
                { throw FaceStoreError.unavailable },
                operation: {
                    await index.removeMissingPhotos(from: absent, library: 4, now: { initial + elapsed }) { absent }
                })
        }
        func requestCleanup(after elapsed: Duration = .zero) async -> FaceIndex.Need {
            await index.need(
                model: nil, allowsInstallation: false, permitsWork: false, library: 4, inventory: absent,
                now: initial + elapsed, installed: {})
        }
        await refuseCleanup()
        if case .deferred(let delay, nil) = await requestCleanup() {
            #expect(delay == .seconds(1))
        } else {
            Issue.record("Only a deferred cleanup retry should remain")
        }
        #expect(try store.faces(in: photo).first?.person == marked.id)
        if case .removal = await requestCleanup(after: .seconds(1)) {
            await refuseCleanup(after: .seconds(1))
        } else {
            Issue.record("The same inventory must still have pending cleanup")
        }
        if case .deferred(let delay, nil) = await requestCleanup(after: .seconds(1)) {
            #expect(delay == .seconds(2))
        } else {
            Issue.record("A repeated refusal must remain deferred")
        }
        if case .removal = await requestCleanup(after: .seconds(3)) {
            await index.removeMissingPhotos(from: absent, library: 4) { absent }
        } else {
            Issue.record("The same inventory must retry again after a second refusal")
        }
        #expect(try store.faces(in: photo).isEmpty)
        #expect(try store.analyzedPhotos(version: version) == [other])
        try store.replaceFaces([FaceAnalysis(uid: photo, faces: detected)], version: version)

        let opens = Mutex(0)
        await TestDerivedCipher.$beforeOpen.withValue(
            {
                if opens.withLock({ count in
                    count += 1
                    return count
                }) == 1 {
                    throw FaceStoreError.unavailable
                }
            },
            operation: { await index.removeMissingPhotos(from: active, library: 5) { active } })
        #expect(
            try store.analyzedPhotos(version: version) == members, "an unverified read cannot remove a present photo")
        await index.close()
    }

    @Test func anExistingSmartSearchAccountDoesNotStartFaceRecognition() async throws {
        let payload = Data("model".utf8)
        let local = localModelEntry()
        let (face, url) = faceEntry(payload: payload)
        let photo = uid("portrait")
        let native = RecordingNativeSearch(results: [photo])
        let harness = try makeHarness(
            catalog: .init(entries: [local, face]), payloads: [url: payload], assets: [photo], nativeSearch: native,
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        try harness.stateStore.save(.init(isEnabled: true, selectedModelID: local.id))
        await harness.lifecycle.start()
        await harness.lifecycle.noteConditionsChanged()
        _ = await harness.lifecycle.performBackgroundCatchUp()
        await harness.faces?.installation?.value
        #expect(harness.transport.downloadCount == 0)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.faceDatabaseURL.path))
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text) == [photo])
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        _ = await harness.lifecycle.performBackgroundCatchUp()
        await harness.faces?.installation?.value
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        let recognized = try #require(try await harness.lifecycle.people(in: photo).first)
        let person = try #require(try await harness.lifecycle.person(recognized.person))
        try await harness.lifecycle.editPerson(.update(person, [.name("Mila")]))
        let overview = try await harness.lifecycle.peopleDirectory()
        let detail = try await harness.lifecycle.personDetail(person.id)
        let info = try await harness.lifecycle.photoPeople(photo)
        let suggestions = try await harness.lifecycle.peopleSearchSuggestions(query: "Mila")
        #expect(suggestions.presented?.first?.id == person.id)
        let oldSession = try #require(await harness.lifecycle.currentSnapshot().peopleSession)
        let names = try await harness.lifecycle.queryMatches("Mila", scope: .all, limit: 1)
        let previousNames = try #require(names.names)
        await harness.lifecycle.setFaceRecognition(false, intent: 2)
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        #expect(overview.visible.isEmpty && detail.presented == nil)
        #expect(info.presented == nil && suggestions.presented == nil && !previousNames.valid)
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text) == [photo])
        await harness.lifecycle.setFaceRecognition(true, intent: 3)
        await #expect(throws: FaceStoreError.unavailable) {
            try await harness.lifecycle.editPerson(.update(person, [.name("Old")]), session: oldSession)
        }
        #expect(try await harness.lifecycle.person(person.id)?.details.name == "Mila")
        #expect(try await harness.lifecycle.people(in: photo).first?.person == person.id)
        #expect(detail.presented == nil && info.retainedMembers(identifiedBy: \.person).isEmpty)
        #expect(harness.transport.downloadCount == 1)
        let active = try await harness.lifecycle.photoPeople(photo)
        // The second tap reaches the lifecycle first. It still retires all earlier reads.
        await harness.lifecycle.setFaceRecognition(true, intent: 5)
        await harness.lifecycle.setFaceRecognition(false, intent: 4)
        #expect(active.retainedMembers(identifiedBy: \.person).isEmpty)
        #expect(try await harness.lifecycle.people(in: photo).first?.person == person.id)
        await harness.lifecycle.setFaceRecognition(false, intent: 6)
        // Only People must wait for the full list before removing the old photo.
        harness.assets.setSnapshot(.init(uids: [], isAuthoritative: true, isAuthoritativeForFaces: false))
        await harness.lifecycle.noteLibraryChanged()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(try await harness.faces?.read { try $0.analyzedPhotos() } == [photo])
        await harness.lifecycle.shutdown()

        let restarted = try makeHarness(
            catalog: .init(entries: [local, face]), payloads: [:], assets: [], root: harness.layout.rootDirectory,
            nativeSearch: native, makeFaceAnalyzer: { _ in throw FaceStoreError.unavailable })
        restarted.governor.set(false)
        await restarted.lifecycle.start()
        _ = await restarted.lifecycle.performBackgroundCatchUp()
        #expect(try await restarted.faces?.read { try $0.analyzedPhotos().isEmpty } == true)
        #expect(restarted.transport.downloadCount == 0)
        await restarted.lifecycle.shutdown()
    }

    @Test func switchingFacesOffJoinsOnlyRecognitionAndDiscardsLateAnalysis() async throws {
        let payload = Data("model".utf8)
        let local = localModelEntry()
        let (face, url) = faceEntry(payload: payload)
        let photo = uid("portrait")
        let held = ContinuationGate()
        let calls = CommitCounter()
        let harness = try makeHarness(
            catalog: .init(entries: [local, face]), payloads: [url: payload], assets: [photo],
            nativeSearch: RecordingNativeSearch(results: [photo]),
            makeFaceAnalyzer: { model in
                OneFaceAnalyzer(version: .init(detectorRevision: "r", model: model.entry.descriptor)) {
                    calls.increment()
                    await held.wait()
                }
            })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let lifecycle = harness.lifecycle
        await lifecycle.start()
        await lifecycle.setFaceRecognition(true, intent: 1)
        #expect(try harness.stateStore.load()?.isEnabled == false)
        #expect(harness.transport.downloadCount == 0)
        harness.transport.blockNextDownload()
        await lifecycle.enable(with: local.id)
        await harness.transport.waitForBlockedDownload()
        await lifecycle.setFaceRecognition(false, intent: 2)
        #expect(!harness.transport.isBlocked)
        #expect(await lifecycle.performBackgroundCatchUp() == .complete)
        #expect(try await lifecycle.searchUIDs("receipt", scope: .text) == [photo])
        await lifecycle.setFaceRecognition(true, intent: 3)
        await held.waitForEntry()
        let directory = try await lifecycle.peopleDirectory()
        #expect(directory.finding)
        let snapshots = await lifecycle.snapshots()
        let stop = Task { await lifecycle.setFaceRecognition(false, intent: 4) }
        for await state in snapshots where state.faceIntent == 4 {
            #expect(state.peopleSession == nil)
            break
        }
        let waiting = await lifecycle.snapshots()
        let restart = Task { await lifecycle.setFaceRecognition(true, intent: 5) }
        for await state in waiting where state.faceIntent == 5 {
            #expect(state.peopleSession == nil)
            break
        }
        held.release()
        await stop.value
        await restart.value
        #expect(await lifecycle.performBackgroundCatchUp() == .complete)
        #expect(calls.value == 2, "The late result must not have marked this photo as completed")
        #expect(try await !lifecycle.peopleDirectory().finding)
        #expect(try await lifecycle.people(in: photo).count == 1)
        await lifecycle.shutdown()
    }

    @Test(arguments: [false, true])
    func thePeopleSearchStaysShownWhileOtherWorkTakesItsTurn(similarity: Bool) async throws {
        let payload = Data("model".utf8)
        let (search, searchURL) = downloadableEntry(id: "search", payload: payload)
        let (face, url) = faceEntry(payload: payload)
        let photos = (0..<200).map { uid("claim-\($0)") }
        let looked = Mutex(false)
        let embedder = Mutex<CountingEmbedder?>(nil)
        let suspended = ContinuationGate()
        let native = RecordingNativeSearch(
            results: [], unfinishedQuanta: .max,
            afterProgressReport: { if looked.withLock({ $0 }) { await suspended.wait() } })
        let harness = try makeHarness(
            catalog: .init(entries: [face, search]), payloads: [url: payload, searchURL: payload], assets: photos,
            nativeSearch: similarity ? nil : native, nativeAnalysisQuantumAssets: 1,
            makeFaceAnalyzer: {
                OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) {
                    let first = looked.withLock {
                        defer { $0 = true }
                        return !$0
                    }
                    if first, similarity { await embedder.withLock({ $0 })?.blockNextEmbedding() }
                }
            })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        embedder.withLock { $0 = harness.provider.embedder }
        _ = try await MLModelInstaller(layout: harness.layout, transport: harness.transport).install(face) { _ in }
        let faces = try #require(harness.faces)
        try harness.stateStore.save(.init(isEnabled: true, faceRecognitionEnabled: true))
        await harness.lifecycle.start()
        if similarity { await harness.lifecycle.enable(with: search.id) }

        if similarity {
            await harness.provider.embedder.waitUntilEmbeddingStarted()
        } else {
            await suspended.waitForEntry()
        }
        #expect(try await harness.lifecycle.peopleDirectory().finding)
        harness.governor.set(false)
        suspended.release()
        await harness.provider.embedder.releaseEmbedding()
        await harness.lifecycle.shutdown()
    }

    @Test func aParkedPreviewWakesOnlyForItsOwnChanges() async throws {
        let payload = Data("weights".utf8)
        let local = localModelEntry()
        let (face, url) = faceEntry(payload: payload)
        let photo = uid("portrait")
        let other = uid("other")
        let readings = Mutex<[PhotoUID]>([])
        let inputs = Mutex<FacePreviewInputs?>(nil)
        let harness = try makeHarness(
            catalog: .init(entries: [local, face]), payloads: [url: payload], assets: [photo, other],
            nativeSearch: RecordingNativeSearch(results: [photo]),
            makeFaceAnalyzer: { model in
                OneFaceAnalyzer(
                    version: .init(detectorRevision: "r", model: model.entry.descriptor),
                    read: { input in
                        let visit = readings.withLock {
                            $0.append(input.uid)
                            return $0.count(where: { $0 == input.uid })
                        }
                        if visit == 1 { input.reject(payload) }
                        if visit == 2 {
                            #expect(input.rejected == payload)
                            // A repair after the read must survive settlement of the older rejection. A read that
                            // keeps the old signal refuses the new one; ending here fails below instead of waiting.
                            guard inputs.withLock({ $0?.arrived(photo) }) == true else { return }
                        }
                        if visit < 3 { throw FacePreviewFailure.undecodable }
                    })
            })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let index = try #require(harness.faces)
        inputs.withLock { $0 = index.access.previews }
        _ = try await MLModelInstaller(layout: harness.layout, transport: harness.transport).install(face) { _ in }
        await harness.lifecycle.start()
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        await harness.lifecycle.enable(with: local.id)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        guard case .waiting(let idle) = await harness.lifecycle.currentSnapshot().indexingState else {
            Issue.record("Parked photos are unfinished")
            return
        }
        #expect(!idle.hasUnknownWork && idle.deferredWorkUnits == 2)
        let waiting = try await harness.lifecycle.peopleDirectory()
        #expect(!waiting.finding && waiting.progress != 1, "Only unreadable previews are left")
        await harness.lifecycle.releaseMemory()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        harness.governor.set(false)
        try #require(index.access.previews.arrived(photo), "Without its signal the retry below never comes")
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(readings.withLock { $0 } == [photo, other])
        harness.governor.set(true)
        // The loop is already waiting, so this is one kick() and a wait for its pass. No timer or catalog refresh.
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(readings.withLock { $0 } == [photo, other, photo, photo])
        #expect(try await index.read { try $0.analyzedPhotos() } == [photo])
        #expect(try await harness.lifecycle.peopleDirectory().progress == 0.5)
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text) == [photo])
        await harness.lifecycle.shutdown()
    }

    @Test func aPendingFaceDownloadKeepsCompletedNativeWorkBelowFullProgress() async throws {
        let runtime = LibraryRuntimeState()
        let attempts = CommitCounter()
        let local = localModelEntry()
        let payload = Data("model".utf8)
        let (face, url) = faceEntry(payload: payload)
        let native = RecordingNativeSearch(results: [])
        let harness = try makeHarness(
            catalog: .init(entries: [face, local]), payloads: [:], assets: [uid("a")],
            nativeSearch: native, runtime: runtime,
            resourceCoordinator: LibraryResourceCoordinator(runtimeState: LibraryRuntimeState()),
            permitsFaceDownload: {
                attempts.increment()
                return false
            },
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        runtime.update { $0.memoryPressure = .critical }
        await harness.lifecycle.start()
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        await harness.lifecycle.enable(with: local.id)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(native.indexCount > 0)
        #expect(attempts.value == 0)
        runtime.update { $0.memoryPressure = .normal }
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(attempts.value > 0)
        let snapshot = await harness.lifecycle.currentSnapshot()
        let status = MLSmartSearchPresentation(snapshot: snapshot)
        #expect(!status.presentsAsReady)
        #expect(status.progressFraction != 1)
        #expect(!snapshot.permitsAutomaticSuggestionGeneration)
        #expect(!snapshot.permitsAutomaticSuggestionMetadata)
        await harness.lifecycle.shutdown()

        let layout = harness.layout
        let (replacement, newURL) = faceEntry(payload: payload, revision: "next")
        let transport = ScriptedTransport(
            payloads: [url: payload, newURL: payload], failFirst: [url: 1], failure: CancellationError())
        let gate = AppleSmartSearchWorkGate(visibleMediaDemandActive: { false }, runtimeState: runtime)
        let installer = MLModelInstaller(layout: layout, transport: transport)
        let index = FaceIndex(
            layout: layout, installer: installer, permitsDownload: { gate.permitsAutomaticDownload() },
            makeStore: {
                SQLiteFaceStore(
                    url: layout.faceDatabaseURL, accountIdentifier: "fixture", cipher: TestDerivedCipher(key: 1))
            }, makeAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        let inventory = MLAssetInventorySnapshot.authoritative([uid("a")])
        // test-rule-exception: The instant anchors both requests. The test never waits or measures elapsed time.
        let start = ContinuousClock.now
        index.access.enable()
        await index.open(now: start)
        await index.removeMissingPhotos(from: inventory, library: 0) { inventory }
        func request(_ entry: MLModelCatalogEntry = face) async -> FaceIndex.Need {
            await index.need(
                model: entry, allowsInstallation: true, permitsWork: true, library: 0,
                inventory: inventory, now: start, installed: {})
        }
        runtime.update {
            $0.executionOpportunity = .backgroundPermitted
            $0.backgroundTurns = [.searchIndex]
            $0.network = .init(usedInterfaces: [])
        }
        _ = await request()
        await index.installation?.value
        #expect(transport.downloadCount == 0, "A background transfer needs confirmed Wi-Fi")
        runtime.update { $0.network = .init(usedInterfaces: [.wifi]) }
        _ = await request()
        await index.installation?.value
        _ = await request()
        await index.installation?.value
        guard case .analysis = await request() else {
            Issue.record("A cancelled download must be eligible again as soon as the conditions allow it")
            return
        }
        #if DEBUG
            let held = ContinuationGate()
            let wait: @Sendable () async -> Void = { await held.wait() }
            await MLModelInstaller.$afterPublishing.withValue(wait) {
                _ = await request(replacement)
            }
            await held.waitForEntry()
            _ = await request()
            held.release()
            await index.installation?.value
            let revision = try #require(face.downloadPlan?.revision)
            #expect(installer.installedRecord(for: face, revision: revision) != nil)
        #endif
        await index.close()
    }

    @Test func aFailedFaceTransferStopsUntilTheArtifactChanges() async throws {
        let payload = Data("weights".utf8)
        let (face, url) = faceEntry(payload: payload)
        let (replacement, newURL) = faceEntry(payload: payload, revision: "rev2")
        let inventory = MLAssetInventorySnapshot.authoritative([uid("a")])
        let start = MLSmartSearchLifecycle.Configuration().retryNow()
        let failures: [(any Error, Int)] = [
            (MLArtifactTransportError.httpStatus(404), 1), (MLArtifactTransportError.httpStatus(410), 1),
            (MLModelInstallError.ambiguousModelArtifact, 1), (URLError(.timedOut), 3), (CancellationError(), 3),
            (FaceTransferPause.policy, 4),
        ]
        for (error, limit) in failures {
            let paused = error is FaceTransferPause
            let transport = ScriptedTransport(
                payloads: [url: payload, newURL: payload], failFirst: [url: paused ? 3 : 50], failure: error)
            let elapsed = Mutex(0)
            let harness = try makeHarness(
                catalog: .init(entries: [face]), payloads: [:], assets: inventory.uids,
                retryNow: { start + .seconds(elapsed.withLock { $0 }) }, transportOverride: transport,
                makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) }
            )
            defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
            let index = try #require(harness.faces)
            index.access.enable()
            await index.open()
            await index.removeMissingPhotos(from: inventory, library: 0) { inventory }
            func request(_ entry: MLModelCatalogEntry?, after seconds: Int) async {
                elapsed.withLock { $0 = seconds }
                _ = await index.need(
                    model: entry, allowsInstallation: true, permitsWork: true, library: 0, inventory: inventory,
                    now: start + .seconds(seconds), installed: {})
                await index.installation?.value
            }
            transport.blockNextDownload()
            async let first: Void = request(face, after: 0)
            await transport.waitForBlockedDownload()
            elapsed.withLock { $0 = 600 }
            transport.releaseBlockedDownload()
            await first
            let immediate = error is CancellationError || paused
            await request(face, after: 600)
            #expect(transport.downloadCount == (immediate ? 2 : 1))
            await request(face, after: 601)
            #expect(transport.downloadCount == (paused ? 3 : min(2, limit)))
            await request(face, after: 602)
            #expect(transport.downloadCount == (paused ? 4 : immediate ? 3 : min(2, limit)))
            for attempt in 1...4 { await request(face, after: attempt * 1_000) }
            #expect(
                await index.availability(for: face) == .pending, "Reconnecting cannot restart an exhausted transfer")
            _ = index.access.revoke()
            await index.stopRecognition()
            index.access.enable()
            await request(nil, after: 5_000)
            await request(face, after: 6_000)
            #expect(transport.downloadCount == limit)
            await request(replacement, after: 7_000)
            #expect(transport.downloadCount == limit + 1)
            let step = try await index.runStep(
                model: replacement, inventory: inventory, libraryGeneration: 0, maximumPhotos: 1,
                isCurrent: { true }, shouldContinue: { true })
            #expect(step.remaining == 0 && step.photos == 1)
            #expect(try await index.read { try $0.analyzedPhotos() } == Set(inventory.uids))
            await index.close()
        }

        // A download that gave up ends the search.
        let gone = ScriptedTransport(
            payloads: [url: payload], failFirst: [url: 1], failure: MLArtifactTransportError.httpStatus(404))
        let stopped = try makeHarness(
            catalog: .init(entries: [face]), payloads: [:], assets: inventory.uids, transportOverride: gone,
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        defer { try? FileManager.default.removeItem(at: stopped.layout.rootDirectory) }
        try stopped.stateStore.save(.init(isEnabled: true, faceRecognitionEnabled: true))
        await stopped.lifecycle.start()
        _ = await stopped.lifecycle.performBackgroundCatchUp()
        await stopped.faces?.installation?.value
        #expect(gone.downloadCount == 1)
        #expect(try await !stopped.lifecycle.peopleDirectory().finding)
        await stopped.lifecycle.shutdown()

        // A server without ranges: the background cannot continue, so it asks only once.
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(executionOpportunity: .backgroundPermitted))
        let transport = ScriptedTransport(
            payloads: [url: payload], failFirst: [url: 1], failure: FaceTransferPause.foreground)
        let harness = try makeHarness(
            catalog: .init(entries: [face]), payloads: [:], assets: inventory.uids, transportOverride: transport,
            runtime: runtime,
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let index = try #require(harness.faces)
        index.access.enable()
        await index.open()
        await index.removeMissingPhotos(from: inventory, library: 0) { inventory }
        func requestAll() async {
            for _ in 1...3 {
                _ = await index.need(
                    model: face, allowsInstallation: true, permitsWork: true, library: 0, inventory: inventory,
                    now: start + .seconds(1_000), installed: {})
                await index.installation?.value
            }
        }
        await requestAll()
        #expect(transport.downloadCount == 1)
        runtime.update { $0.executionOpportunity = .foregroundActive }
        await requestAll()
        #expect(transport.downloadCount == 2)
        #expect(await index.availability(for: face) == .pending)
        await index.close()
    }

    @Test(arguments: [false, true])
    func faceInstallationWaitsForEnoughSpaceToResumeItsPartial(duringTransfer: Bool) async throws {
        let payload = Data("weights".utf8)
        let (face, url) = faceEntry(payload: payload)
        let inventory = MLAssetInventorySnapshot.authoritative([uid("portrait")])
        let runtime = LibraryRuntimeState()
        let required = MLModelInstaller.storageReserveBytes + Int64(payload.count - 2)
        let space = FreeSpace(duringTransfer ? required + 2 : required - 1)
        let transport = ScriptedTransport(
            payloads: [url: payload], failFirst: [url: duringTransfer ? 4 : 0], failure: URLError(.timedOut))
        let initial = MLSmartSearchLifecycle.Configuration().retryNow()
        let elapsed = Mutex(0)
        let harness = try makeHarness(
            catalog: .init(entries: [face]), payloads: [:], assets: inventory.uids,
            retryNow: { initial + .seconds(elapsed.withLock { $0 }) }, transportOverride: transport, runtime: runtime,
            freeSpace: space,
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let index = try #require(harness.faces)
        let staging = harness.layout.stagingDirectory(for: face.id, revision: try #require(face.downloadPlan).revision)
        let partial = staging.appendingPathComponent("Model.mlmodelc/weights.bin.partial")
        try FileManager.default.createDirectory(
            at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        let signals = AsyncStream<Void>.makeStream()
        defer { signals.continuation.finish() }
        index.access.enable()
        await index.open()
        await index.removeMissingPhotos(from: inventory, library: 0) { inventory }
        func request(after seconds: Int) async {
            elapsed.withLock { $0 = seconds }
            _ = await index.need(
                model: face, allowsInstallation: true, permitsWork: true, library: 0, inventory: inventory,
                now: initial + .seconds(seconds), installed: { signals.continuation.yield() })
            await index.installation?.value
        }
        if duringTransfer {
            await request(after: 0)
            #expect(transport.downloadCount == 1)
            transport.blockNextDownload()
            async let interrupted: Void = request(after: 1)
            await transport.waitForBlockedDownload()
            space.value = required - 1
            try payload.prefix(2).write(to: partial)
            transport.releaseBlockedDownload()
            await interrupted
        } else {
            try payload.prefix(2).write(to: partial)
            await request(after: 0)
        }
        let attempts = duringTransfer ? 2 : 0
        #expect(await index.availability(for: face) == .insufficientStorage(requiredBytes: required))
        #expect(transport.downloadCount == attempts)
        for sample in 1...3 {
            runtime.publishStorageCapacity(required - 1)
            await request(after: sample * 100)
        }
        space.value = required
        await request(after: 400)
        try #require(transport.downloadCount == attempts, "A generic wake cannot stand in for a storage sample")
        if duringTransfer {
            _ = index.access.revoke()
            await index.stopRecognition()
            runtime.publishStorageCapacity(required)
            await request(after: 450)
            #expect(transport.downloadCount == attempts)
            index.access.enable()
            await request(after: 500)
        }
        runtime.publishStorageCapacity(required)
        runtime.publishStorageCapacity(required)
        for await _ in signals.stream {
            await request(after: 500)
            if transport.downloadCount > attempts { break }
        }
        #expect(transport.downloadCount == attempts + 1)
        if duringTransfer {
            await request(after: 501)
            #expect(transport.downloadCount == 3)
            await request(after: 502)
            await request(after: 600)
            #expect(transport.downloadCount == 4, "Only the three transfer failures exhaust the budget")
            await index.close()
            return
        }
        let step = try await index.runStep(
            model: face, inventory: inventory, libraryGeneration: 0, maximumPhotos: 1,
            isCurrent: { true }, shouldContinue: { true })
        #expect(step.remaining == 0 && step.photos == 1)
        await index.close()
    }

    @Test func anOpenPersonShowsPhotosAfterTheNextAnalysisStep() async throws {
        let payload = Data("model".utf8)
        let (face, url) = faceEntry(payload: payload)
        let version = FaceAnalysisVersion(detectorRevision: "r", model: face.descriptor)
        let second = ContinuationGate()
        let third = ContinuationGate()
        let attempts = CommitCounter()
        // The progress checkpoint covers two photos at this inventory size. Start just before the first shared step.
        let photos = (0..<200).map { uid("detail-\($0)") }
        let harness = try makeHarness(
            catalog: .init(entries: [face]), payloads: [url: payload], assets: photos,
            nativeAnalysisQuantumAssets: 1,
            makeFaceAnalyzer: { _ in
                OneFaceAnalyzer(version: version) {
                    attempts.increment()
                    switch attempts.value {
                    case 2: await second.wait()
                    case 3: await third.wait()
                    default: break
                    }
                }
            })
        defer {
            harness.governor.set(false)
            second.release()
            third.release()
            try? FileManager.default.removeItem(at: harness.layout.rootDirectory)
        }
        _ = try await MLModelInstaller(layout: harness.layout, transport: harness.transport).install(face) { _ in }
        let faces = try #require(harness.faces)
        faces.access.enable()
        await faces.open()
        let store = try #require(await faces.store)
        let first = photos[0]
        let detected = try #require(
            try await OneFaceAnalyzer(version: version).faces(in: faces.access.previews.begin(first), check: {}))
        try store.replaceFaces([FaceAnalysis(uid: first, faces: detected)], version: version)
        try store.replaceFaces(photos[1..<19].map { FaceAnalysis(uid: $0, faces: []) }, version: version)
        let person = try #require(try store.faces(in: first).first?.person)

        harness.governor.set(false)
        try harness.stateStore.save(.init(isEnabled: true, faceRecognitionEnabled: true))
        await harness.lifecycle.start()
        harness.governor.set(true)
        let catchUp = Task { await harness.lifecycle.performBackgroundCatchUp() }
        defer { catchUp.cancel() }

        await second.waitForEntry()
        let visible = try await harness.lifecycle.personDetail(person)
        #expect(visible.current?.photos == [first, photos[19]])
        second.release()
        await third.waitForEntry()

        #expect(visible.current == nil, "the second analysis published a new face revision")
        #expect(try store.current(photos[20...20], version: version) == [photos[20]])
        let updated = try await harness.lifecycle.personDetail(person)
        #expect(updated.current?.photos == [first, photos[19], photos[20]])
        harness.governor.set(false)
        third.release()
        catchUp.cancel()
        _ = await catchUp.value
        await harness.lifecycle.shutdown()
    }

    @Test func smartSearchFindsPeopleByNameAndDeletesThemWhenItIsTurnedOff() async throws {
        let payload = Data("model".utf8)
        let (search, searchURL) = downloadableEntry(id: "search", payload: payload)
        let (face, faceURL) = faceEntry(payload: payload)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let account = LibraryDatabaseLocation.prepareAccountDirectory(uid: "fixture", in: base)
        let root = account.appendingPathComponent(SmartSearchLocalFiles.productionDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        let flaky = FlakyStateStore(layout: .init(rootDirectory: root))
        let beforeRecovery = try makeHarness(
            catalog: .init(entries: [face, search]), payloads: [searchURL: payload, faceURL: payload],
            assets: [uid("a"), uid("b")], root: root, stateStoreOverride: flaky,
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        let startingFaces = try #require(beforeRecovery.faces)
        beforeRecovery.assets.setSnapshot(
            .init(uids: [uid("a"), uid("b"), uid("other")], uidsWithoutFaces: [uid("other")], isAuthoritative: true))
        await beforeRecovery.lifecycle.start()
        #expect(!FileManager.default.fileExists(atPath: beforeRecovery.layout.faceDatabaseURL.path))

        beforeRecovery.governor.set(false)
        await beforeRecovery.lifecycle.setFaceRecognition(true, intent: 1)
        await beforeRecovery.lifecycle.enable(with: search.id)
        #expect(await beforeRecovery.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(beforeRecovery.transport.downloadCount == 1)
        beforeRecovery.governor.set(true)
        await beforeRecovery.lifecycle.noteConditionsChanged()
        #expect(await waitUntil { (try? await startingFaces.read { try $0.analyzedPhotos().count }) == 2 })
        #expect(try await startingFaces.read { try $0.analyzedPhotos() } == [uid("a"), uid("b")])
        #expect(await waitUntil { (try? await beforeRecovery.lifecycle.peopleDirectory().progress) == 1 })
        let detected = try #require(try await beforeRecovery.lifecycle.people(in: uid("a")).first)
        await beforeRecovery.lifecycle.releaseMemory()
        let originalPerson = try #require(try await beforeRecovery.lifecycle.person(detected.person))
        #expect(originalPerson.photoCount == 2 && !originalPerson.areDetailsUnreadable)
        let details = FacePersonDetails(
            name: "Anna", birthDate: .init(year: 2000, month: 3, day: 1), contact: .init(name: "Anna"),
            coverID: originalPerson.cover?.id)
        #expect(try await beforeRecovery.lifecycle.peopleDirectory().visible.isEmpty)
        try await beforeRecovery.lifecycle.editPerson(
            .update(
                originalPerson,
                [
                    .name(details.name), .birthday(details.birthDate), .contact(details.contact),
                    .cover(details.coverID),
                ]))
        #expect(try await beforeRecovery.lifecycle.peopleDirectory().visible.first?.details == details)
        await beforeRecovery.lifecycle.shutdown()
        try #require(LibraryDatabaseLocation.purgeScopeRecoveryAccountData(uid: "fixture", in: base))

        let harness = try makeHarness(
            catalog: .init(entries: [face, search]), payloads: [searchURL: payload, faceURL: payload],
            assets: [], root: root, stateStoreOverride: flaky,
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        let faces = try #require(harness.faces)
        harness.assets.setHydrating([])
        await harness.lifecycle.start()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(try await harness.lifecycle.peopleDirectory().visible.isEmpty)
        #expect(try await faces.read { try $0.analyzedPhotos() } == [uid("a"), uid("b")])
        _ = try await MLModelInstaller(layout: harness.layout, transport: harness.transport).install(face) { _ in }
        harness.assets.setSnapshot(
            .init(uids: [uid("a"), uid("b"), uid("other")], uidsWithoutFaces: [uid("other")], isAuthoritative: true))
        await harness.lifecycle.noteLibraryChanged()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        let person = try #require(try await harness.lifecycle.person(originalPerson.id))
        #expect(person.details == details && person.photoCount == 2)
        let named = try #require(try await harness.lifecycle.person(person.id))
        try await harness.lifecycle.editPerson(.update(named, [.name("Änna Muster")]))
        let reversed = try await harness.lifecycle.queryMatches("must ann", scope: .all, limit: 1)
        #expect(reversed.current.all.isSuperset(of: [uid("a"), uid("b")]))
        let renamed = try #require(try await harness.lifecycle.person(person.id))
        try await harness.lifecycle.editPerson(.update(renamed, [.name(details.name)]))
        let visibleDetail = try await harness.lifecycle.personDetail(person.id)
        let visibleDirectory = try await harness.lifecycle.peopleDirectory()
        let visibleInfo = try await harness.lifecycle.photoPeople(uid("a"))
        try await MutableAssets.$queryInventory.withValue(.authoritative([uid("b")])) { () async throws -> Void in
            #expect(try await harness.lifecycle.photoPeople(uid("a")).current?.isEmpty == true)
            #expect(try await harness.lifecycle.personDetail(person.id).current?.photos == [uid("b")])
        }
        await harness.lifecycle.noteLibraryChanged()
        #expect(visibleDetail.current == nil)
        #expect(visibleDetail.presented?.photos == [uid("a"), uid("b")])
        #expect(visibleDirectory.visible.map(\.id) == [person.id])
        #expect(visibleInfo.retainedMembers(identifiedBy: \.person).map(\.person) == [person.id])
        for hide in [true, false] {
            let reading = ContinuationGate()
            let count = CommitCounter()
            let pendingRead = Task {
                try await MutableAssets.$beforeRead.withValue({
                    count.increment()
                    if count.value == 2 { await reading.wait() }
                }) { try await harness.lifecycle.peopleDirectory() }
            }
            await reading.waitForEntry()
            if hide {
                let change = try #require(try await harness.lifecycle.editPerson(.hide(person, true)))
                #expect(try await harness.lifecycle.person(person.id) == nil)
                #expect(visibleDetail.isRevoked && visibleDetail.presented == nil)
                #expect(!visibleDirectory.admitsMerge(person.id) && visibleDirectory.visible.isEmpty)
                #expect(visibleInfo.retainedMembers(identifiedBy: \.person).isEmpty)
                try await harness.lifecycle.editPerson(.undo(change))
            } else {
                await harness.lifecycle.noteLibraryChanged()
            }
            reading.release()
            await #expect(throws: FaceStoreError.changed) { _ = try await pendingRead.value }
        }
        // The limit is for the ranked candidates of the picture search. A name finds every photo of its person.
        #expect(Set(try await harness.lifecycle.searchUIDs("anna", limit: 1)).isSuperset(of: [uid("a"), uid("b")]))
        let typed = try await harness.lifecycle.queryMatches("Anna", scope: .all, limit: 1)
        #expect(typed.person == nil, "Typing a name does not pick a person")
        let noName = try await harness.lifecycle.queryMatches("Unmatched name", scope: .all, limit: 1)
        #expect(noName.names == nil, "an ordinary query without a name hit does not observe face batches")
        let picked = await MLSmartSearchQueryCoordinator(
            lifecycle: harness.lifecycle, initialScope: .semantic, debounce: .zero)
        @MainActor func finishPick(words: String) async {
            picked.update(query: words, person: person.id)
            await withCheckedContinuation { done in
                withObservationTracking {
                    _ = picked.isSearching
                } onChange: {
                    done.resume()
                }
            }
        }
        @MainActor func waitForPickedPhotos(
            _ photos: Set<PhotoUID>, using coordinator: MLSmartSearchQueryCoordinator
        ) async {
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            defer { continuation.finish() }
            var iterator = events.makeAsyncIterator()
            repeat {
                let current = withObservationTracking {
                    let filter = coordinator.personFilter(for: person.id)
                    return filter?.isCurrent == true ? filter?.photos : nil
                } onChange: {
                    continuation.yield()
                }
                if current == photos { return }
            } while await iterator.next() != nil
        }

        await finishPick(words: "")
        #expect(await picked.personFilter(for: person.id)?.photos == [uid("a"), uid("b")])
        await FixedTextEncoder.$unavailable.withValue(true) { await finishPick(words: "receipt") }
        #expect(await picked.personFilter(for: person.id)?.terms == "receipt")
        #expect(await picked.personFilter(for: person.id)?.photos == [uid("a"), uid("b")])
        #expect(await picked.matches(forCommittedQuery: "receipt", person: person.id)?.all.isEmpty == true)
        do {
            harness.governor.set(false)
            defer { harness.governor.set(true) }
            var database: OpaquePointer?
            try #require(sqlite3_open(harness.layout.faceDatabaseURL.path, &database) == SQLITE_OK)
            defer { sqlite3_close(database) }
            let faceID = try #require(try await harness.lifecycle.people(in: uid("b")).first).face.id.rawValue
            let damage =
                "CREATE TEMP TABLE saved_face AS SELECT payload FROM faces WHERE face_id=\(faceID);"
                + "UPDATE faces SET payload=x'00' WHERE face_id=\(faceID);"
            try #require(sqlite3_exec(database, damage, nil, nil, nil) == SQLITE_OK)
            await #expect(throws: FaceStoreError.unavailable) {
                try await harness.lifecycle.pickedPersonMatches(person.id, words: "", scope: .all, limit: 1)
            }
            let reads = CommitCounter()
            let changeLibraryOnRecheck: @Sendable () async -> Void = {
                reads.increment()
                if reads.value == 3 { await harness.lifecycle.noteLibraryChanged() }
            }
            await #expect(throws: MLPeopleMembershipPending.self) {
                try await MutableAssets.$beforeRead.withValue(changeLibraryOnRecheck) {
                    try await harness.lifecycle.pickedPersonMatches(person.id, words: "", scope: .all, limit: 1)
                }
            }
            let restore = "UPDATE faces SET payload=(SELECT payload FROM saved_face) WHERE face_id=\(faceID)"
            try #require(sqlite3_exec(database, restore, nil, nil, nil) == SQLITE_OK)

            await finishPick(words: "receipt")
            let ordinary = try #require(await picked.matches(forCommittedQuery: "receipt", person: person.id))
            try #require(!ordinary.all.isEmpty)
            let original = try #require(await picked.personFilter(for: person.id))
            let anchor = try #require(try await harness.lifecycle.people(in: uid("b")).first)
            let source = try #require(try await harness.lifecycle.person(person.id))
            let removed = try #require(try await harness.lifecycle.editPerson(.separateFace(source, anchor)))
            try #require(!original.photos.contains(uid("b")))

            await waitForPickedPhotos([uid("a")], using: picked)
            #expect(await picked.matches(forCommittedQuery: "receipt", person: person.id) == ordinary)
            try await harness.lifecycle.editPerson(.undo(removed))
            await waitForPickedPhotos([uid("a"), uid("b")], using: picked)
            #expect(await picked.matches(forCommittedQuery: "receipt", person: person.id) == ordinary)
        }
        try await FixedTextEncoder.$unavailable.withValue(true) { () async throws -> Void in
            #expect(Set(try await harness.lifecycle.searchUIDs("anna")) == [uid("a"), uid("b")])
            harness.assets.setSnapshot(
                .init(
                    uids: [uid("b"), uid("a"), uid("other")], uidsWithoutFaces: [uid("other")], isAuthoritative: true))
            #expect(try await harness.lifecycle.searchUIDs("anna", limit: 1) == [uid("b"), uid("a")])
            // Check query-time filtering while the excluded photo still has a stored face.
            let queryInventory = MLAssetInventorySnapshot(
                uids: [uid("b"), uid("a")], uidsWithoutFaces: [uid("b")], isAuthoritative: true)
            let filtered = try await MutableAssets.$queryInventory.withValue(queryInventory) {
                try await harness.lifecycle.searchUIDs("anna", limit: 1)
            }
            #expect(filtered == [uid("a")])
            await #expect(throws: FaceStoreError.unavailable) {
                _ = try await harness.lifecycle.searchUIDs("anna", scope: .semantic)
            }
        }
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        harness.governor.set(false)
        func holdSearch(_ gate: ContinuationGate, limit: Int = 50) async throws -> Task<[PhotoUID], any Error> {
            let calls = CommitCounter()
            _ = try await MutableAssets.$beforeRead.withValue(
                { calls.increment() }, operation: { try await harness.lifecycle.searchUIDs("anna", limit: limit) })
            let count = CommitCounter()
            let pending = Task {
                try await MutableAssets.$beforeRead.withValue({
                    count.increment()
                    if count.value == calls.value { await gate.wait() }
                }) { try await harness.lifecycle.searchUIDs("anna", limit: limit) }
            }
            await gate.waitForEntry()
            return pending
        }
        let ranking = try await harness.lifecycle.searchUIDs("anna", scope: .semantic, limit: 1)
        try #require(ranking.count == 1)
        let nameOnly = Set([uid("a"), uid("b")]).subtracting(ranking)
        try #require(!nameOnly.isEmpty)
        let adding = ContinuationGate()
        let beforeLibraryChange = try await holdSearch(adding, limit: 1)
        harness.assets.setSnapshot(
            .init(
                uids: [uid("a"), uid("b"), uid("other"), uid("added")],
                uidsWithoutFaces: [uid("other"), uid("added")], isAuthoritative: true))
        await harness.lifecycle.noteLibraryChanged()
        adding.release()
        let afterLibraryChange = try await beforeLibraryChange.value
        #expect(afterLibraryChange == ranking && nameOnly.isDisjoint(with: afterLibraryChange))

        harness.assets.setHydrating([uid("a"), uid("b")])
        await #expect(throws: MLPeopleMembershipPending.self) {
            try await harness.lifecycle.pickedPersonMatches(person.id, words: "", scope: .all, limit: 1)
        }
        #expect(try await harness.lifecycle.searchUIDs("anna", limit: 1).count <= 1)
        #expect(try await harness.lifecycle.people(in: uid("a")).isEmpty)
        // Photos that only another source still lists belong to no person, also before their faces are gone.
        harness.assets.setSnapshot(
            .init(uids: [uid("a"), uid("b")], uidsWithoutFaces: [uid("a"), uid("b")], isAuthoritative: false))
        #expect(try await harness.lifecycle.searchUIDs("anna", limit: 1).count <= 1)
        let directory = try await harness.lifecycle.peopleDirectory()
        #expect(directory.availability == .pending && directory.progress == nil)
        #expect(directory.visible.isEmpty && directory.named.isEmpty)
        #expect(try await harness.lifecycle.personPhotos(person.id).isEmpty)
        #expect(try await harness.lifecycle.person(person.id) == nil)
        #expect(try await harness.lifecycle.people(in: uid("a")).isEmpty)

        // Cleanup needs a complete inventory of photos in the library, even when indexing is paused.
        harness.governor.set(false)
        harness.assets.setHydrating([uid("a")])
        await harness.lifecycle.noteLibraryChanged()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(try await faces.read { try $0.analyzedPhotos().count } == 2)
        // A cleanup that storage refuses only waits for its retry, so suggestions stay available.
        do {
            var database: OpaquePointer?
            try #require(sqlite3_open(harness.layout.faceDatabaseURL.path, &database) == SQLITE_OK)
            defer { sqlite3_close(database) }
            let damage =
                "CREATE TEMP TABLE saved_faces AS SELECT face_id,payload FROM faces;UPDATE faces SET payload=x'00';"
            try #require(sqlite3_exec(database, damage, nil, nil, nil) == SQLITE_OK)
            harness.governor.set(true)
            harness.assets.set([uid("a")])
            await harness.lifecycle.noteLibraryChanged()
            _ = await harness.lifecycle.performBackgroundCatchUp()
            #expect(await harness.lifecycle.currentSnapshot().permitsAutomaticSuggestionGeneration)
            #expect(try await faces.read { try $0.analyzedPhotos().count } == 2)
            harness.governor.set(false)
            let restore =
                "UPDATE faces SET payload=(SELECT payload FROM saved_faces WHERE saved_faces.face_id=faces.face_id)"
            try #require(sqlite3_exec(database, restore, nil, nil, nil) == SQLITE_OK)
        }
        harness.assets.setSnapshot(.init(uids: [uid("a")], isAuthoritative: false, isAuthoritativeForFaces: true))
        await harness.lifecycle.noteLibraryChanged()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        let faceVersion = FaceAnalysisVersion(detectorRevision: "r", model: face.descriptor)
        #expect(try await faces.read { try $0.analyzedPhotos(version: faceVersion) } == [uid("a")])

        let query = await MLSmartSearchQueryCoordinator(lifecycle: harness.lifecycle, debounce: .zero)
        @MainActor func resolveName() async throws {
            try await FixedTextEncoder.$unavailable.withValue(true) {
                query.update(query: "anna")
                await withCheckedContinuation { done in
                    withObservationTracking {
                        _ = query.isSearching
                    } onChange: {
                        done.resume()
                    }
                }
                let matches = try #require(query.matches(forCommittedQuery: "anna"))
                #expect(matches.all == [uid("a")])
                #expect(matches.ordinary.all.isEmpty)
                #expect(matches.hasNameOnly)
                #expect(query.matches(forCommittedQuery: "anna") === matches)
            }
        }
        try await resolveName()
        harness.assets.setHydrating([uid("a")])
        await harness.lifecycle.noteLibraryChanged()
        #expect(await query.matches(forCommittedQuery: "anna")?.all == [])
        harness.assets.setSnapshot(.init(uids: [uid("a")], isAuthoritative: false, isAuthoritativeForFaces: true))
        await harness.lifecycle.noteLibraryChanged()
        try await resolveName()
        await FixedTextEncoder.$unavailable.withValue(true) {
            await #expect(throws: (any Error).self) {
                try await MutableAssets.$queryInventory.withValue(.authoritative([])) {
                    try await harness.lifecycle.queryMatches("anna", scope: .all, limit: 1)
                }
            }
        }
        let ordinarySearch = try await harness.lifecycle.searchUIDs("anna", scope: .semantic)
        try #require(ordinarySearch == [uid("a")])
        let currentPerson = try #require(try await harness.lifecycle.person(person.id))
        let selection = await MLSmartSearchQueryCoordinator(lifecycle: harness.lifecycle, debounce: .zero)
        @MainActor func selectPerson() async throws -> MLPeopleQueryFilter {
            selection.update(query: "", person: person.id)
            await withCheckedContinuation { done in
                withObservationTracking {
                    _ = selection.isSearching
                } onChange: {
                    done.resume()
                }
            }
            return try #require(selection.personFilter(for: person.id))
        }
        let previous = try await selectPerson()
        let lastFace = try #require(try await harness.lifecycle.people(in: uid("a")).first)
        let lastRemoval = try #require(try await harness.lifecycle.editPerson(.separateFace(currentPerson, lastFace)))
        let empty = try await harness.lifecycle.pickedPersonMatches(
            person.id, words: "anna", scope: .all, limit: 1, retaining: previous)
        if empty?.person?.photos.isEmpty == true {
            await waitForPickedPhotos([], using: selection)
            #expect(await !selection.isMissingPickedPerson(person.id))
        } else {
            Issue.record("The chosen person must stay selected with no matching photos")
        }
        try await harness.lifecycle.editPerson(.undo(lastRemoval))
        if empty != nil { await waitForPickedPhotos([uid("a")], using: selection) }

        let retainedPick = try await selectPerson()
        #expect(retainedPick.photos == [uid("a")])
        let hiding = ContinuationGate()
        let beforeEdit = try await holdSearch(hiding)
        let hidden = try #require(try await harness.lifecycle.editPerson(.hide(currentPerson, true)))
        #expect(retainedPick.photos.isEmpty)
        #expect(await selection.personFilter(for: person.id) == nil)
        #expect(await selection.matches(forCommittedQuery: "", person: person.id) == nil)
        #expect(await selection.isMissingPickedPerson(person.id))
        #expect(try await harness.lifecycle.pickedPersonMatches(person.id, words: "", scope: .all, limit: 1) == nil)
        hiding.release()
        #expect(await query.matches(forCommittedQuery: "anna")?.all == [])
        #expect(try await beforeEdit.value == ordinarySearch)
        await harness.lifecycle.noteLibraryChanged()
        #expect(hidden.canUndo)
        try await harness.lifecycle.editPerson(.undo(hidden))
        try await resolveName()
        let searching = ContinuationGate()
        let pendingSearch = try await holdSearch(searching)
        let editing = ContinuationGate()
        let pendingEdit = Task {
            try await MutableAssets.$beforeRead.withValue({ await editing.wait() }) {
                try await harness.lifecycle.editPerson(.hide(currentPerson, true))
            }
        }
        await editing.waitForEntry()
        flaky.setFailing(true)
        await harness.lifecycle.disableAndPurge()
        #expect(await query.matches(forCommittedQuery: "anna")?.all == [])
        editing.release()
        searching.release()
        await #expect(throws: MLSmartSearchQueryError.staleEpoch) { _ = try await pendingSearch.value }
        await #expect(throws: FaceStoreError.unavailable) { _ = try await pendingEdit.value }
        let failed = await harness.lifecycle.currentSnapshot()
        #expect(!failed.isEnabled && failed.removal == .pending)
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        #expect(await harness.lifecycle.currentSnapshot().peopleSession == nil)
        #expect(!failed.isOff && !failed.canBeTurnedOn)
        #expect(failed.settingsSwitchDisabled(isStarting: false))
        #expect(MLSmartSearchPresentation(snapshot: failed).canRetry)
        if case .failed(let reason) = failed.phase {
            #expect(reason.kind == .storage && reason.isRetryable)
        } else {
            Issue.record("The failed request needs a retry in Settings")
        }
        let persisted = try #require(try flaky.load())
        #expect(persisted.isEnabled && persisted.pendingOperation == nil)
        #expect(await harness.lifecycle.peopleChanges() == nil)
        #expect(FileManager.default.fileExists(atPath: harness.layout.faceDatabaseURL.path))
        await #expect(throws: FaceStoreError.unavailable) { _ = try await harness.lifecycle.peopleDirectory() }
        #expect(await faces.store == nil)
        flaky.setFailing(false)
        await harness.lifecycle.retry()
        #expect(try await faces.read { try $0.persons(minimumPhotos: 1) } == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.faceDatabaseURL.path))
    }

    /// Membership changes interrupt the old turn, even during the rest between expensive reconciliations.
    @Test(arguments: [Duration.seconds(3600), .zero])
    func aLibraryChangeWaitsForTheRunningFacePass(rest: Duration) async throws {
        final class Host: @unchecked Sendable { var changeLibrary: (@Sendable () async -> Void)? }
        let host = Host()
        let checked = ContinuationGate()
        let payload = Data("model".utf8)
        let (search, searchURL) = downloadableEntry(id: "search", payload: payload)
        let (face, faceURL) = faceEntry(payload: payload)
        let library = (0..<5).map { uid("photo-\($0)") }
        let harness = try makeHarness(
            catalog: .init(entries: [face, search]), payloads: [searchURL: payload, faceURL: payload],
            assets: library, restBetweenFaceSweeps: rest,
            makeFaceAnalyzer: {
                OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) {
                    await host.changeLibrary?()
                }
            })
        let changed = [library[2], library[3], library[4], uid("new")]
        host.changeLibrary = { [weak lifecycle = harness.lifecycle, assets = harness.assets] in
            guard assets.current.uids.count == library.count else { return }
            assets.set(changed)
            await lifecycle?.noteLibraryChanged()
            await checked.wait()
        }
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let faces = try #require(harness.faces)
        if rest == .zero {
            let dbURL = harness.layout.faceDatabaseURL
            faces.access.enable()
            try FileManager.default.createDirectory(at: dbURL, withIntermediateDirectories: true)
            await faces.open()
            #expect(await faces.store == nil)
            let openDeadline = try #require(await faces.retryAt)
            try FileManager.default.removeItem(at: dbURL)
            await faces.open(now: openDeadline - .milliseconds(1))
            #expect(await faces.store == nil)
            await faces.open(now: openDeadline)

            // A second transaction can fail or lose authority even though the first removal committed.
            let store = try #require(await faces.store)
            let version = FaceAnalysisVersion(detectorRevision: "r", model: face.descriptor)
            try store.replaceFaces(
                (0...SQLiteFaceStore.photosPerRemoval).map {
                    FaceAnalysis(uid: uid("gone-\($0)"), faces: [])
                }, version: version)
            let empty = MLAssetInventorySnapshot.authoritative([])
            await faces.removeMissingPhotos(from: empty, library: 0) { empty }
            #expect(try store.analyzedPhotos().count == 1)
            await faces.removeMissingPhotos(from: empty, library: 0) { .hydrating }
            #expect(try store.analyzedPhotos().count == 1)
            var db: OpaquePointer?
            try #require(sqlite3_open(harness.layout.faceDatabaseURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            let fail = "CREATE TRIGGER blocked BEFORE DELETE ON face_photos BEGIN SELECT RAISE(ABORT,'blocked'); END;"
            try #require(sqlite3_exec(db, fail, nil, nil, nil) == SQLITE_OK)
            await faces.removeMissingPhotos(from: empty, library: 0) { empty }
            #expect(try store.analyzedPhotos().count == 1)
            let deadline = try #require(await faces.retryAt)
            func next(_ inventory: MLAssetInventorySnapshot, offset: Duration = .zero) async -> FaceIndex.Need {
                await faces.need(
                    model: face, allowsInstallation: true, permitsWork: false, library: 0,
                    inventory: inventory, now: deadline + offset, installed: {})
            }
            guard case .rest(let delay) = await next(empty, offset: .seconds(-1)), delay == .seconds(1) else {
                Issue.record("A failed batch must wait before retrying")
                return
            }
            guard case .removal = await next(empty) else {
                Issue.record("The unchanged library must retry the failed deletion")
                return
            }
            try #require(sqlite3_exec(db, "DROP TRIGGER blocked", nil, nil, nil) == SQLITE_OK)
            await faces.removeMissingPhotos(from: empty, library: 0) { empty }
            #expect(try store.analyzedPhotos().isEmpty)
            guard case .rest = await next(empty),
                case .removal = await next(.authoritative(library))
            else {
                Issue.record("Only the current inventory is clean")
                return
            }
            await faces.close()
            #expect(harness.transport.downloadCount == 0)
        }
        await harness.lifecycle.start()
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        // The first face may own the heavy permit before the search session finishes loading.
        let enabling = Task { await harness.lifecycle.enable(with: search.id) }
        await checked.waitForEntry()
        checked.release()
        await enabling.value
        let expected = Set(rest == .zero ? changed : [])
        let result = await harness.lifecycle.performBackgroundCatchUp()
        #expect(result == (rest == .zero ? .complete : .deferred))
        #expect(try await faces.read { try $0.analyzedPhotos() } == expected)
        await harness.lifecycle.shutdown()
    }

    @Test func photosWhoseFaceAnalysisFailsWaitAndDoNotStopTheOthers() async throws {
        let payload = Data("model".utf8)
        let (search, searchURL) = downloadableEntry(id: "search", payload: payload)
        let (face, faceURL) = faceEntry(payload: payload)
        let missing = uid("missing")
        let attempts = CommitCounter()
        let gated = try makeHarness(
            catalog: .init(entries: [face]), payloads: [faceURL: payload], assets: [],
            makeFaceAnalyzer: {
                let weights = $0.installDirectory.appendingPathComponent("Model.mlmodelc/weights.bin")
                _ = try Data(contentsOf: weights)
                return OneFaceAnalyzer(
                    version: .init(detectorRevision: "r", model: $0.entry.descriptor),
                    failing: [missing], weights: weights, duringAnalysis: { attempts.increment() })
            })
        defer { try? FileManager.default.removeItem(at: gated.layout.rootDirectory) }
        let index = try #require(gated.faces)
        index.access.enable()
        let installer = MLModelInstaller(layout: gated.layout, transport: gated.transport)
        let record = try await installer.install(face) { _ in }
        let folder = gated.layout.installDirectory(for: face.id, revision: record.revision)
        let first = MLAssetInventorySnapshot.authoritative([uid("first")])
        let next = MLAssetInventorySnapshot.authoritative([uid("first"), uid("next")])
        await index.open()
        await index.removeMissingPhotos(from: first, library: 0) { first }
        func request(_ assets: MLAssetInventorySnapshot, admitted: Bool = true) async -> FaceIndex.Need {
            await index.need(
                model: face, allowsInstallation: true, permitsWork: true, library: 0,
                inventory: assets, now: .now + .seconds(10), admitted: { admitted }, installed: {})
        }
        func step(_ assets: MLAssetInventorySnapshot) async throws -> FaceIndex.Step {
            try await index.runStep(
                model: face, inventory: assets, libraryGeneration: 0,
                maximumPhotos: 2, isCurrent: { true }, shouldContinue: { true })
        }
        if case .rest = await request(first, admitted: false) {
        } else {
            Issue.record("Resource pressure must postpone verification")
        }
        guard case .analysis = await request(first) else {
            Issue.record("Expected an installed model")
            return
        }
        func recover(_ assets: MLAssetInventorySnapshot) async throws {
            guard case .rest = await request(assets) else {
                Issue.record("The missing files must be fetched again")
                return
            }
            await index.installation?.value
            #expect(try Data(contentsOf: folder.appendingPathComponent("Model.mlmodelc/weights.bin")) == payload)
            guard case .analysis = await request(assets) else {
                Issue.record("Expected recovery")
                return
            }
            #expect(try await step(assets).remaining == 0)
            #expect(try await index.read { try $0.analyzedPhotos() } == Set(assets.uids))
        }
        // Lose the installation before the first load, then after releasing an active model.
        try FileManager.default.removeItem(at: folder)
        _ = try await step(first)
        #expect(try await index.read { try $0.analyzedPhotos() } == [])
        try await recover(first)
        await index.releaseMemory()
        try FileManager.default.removeItem(at: folder)
        await index.removeMissingPhotos(from: next, library: 0) { next }
        #expect(try await step(next).remaining == 1)
        try await recover(next)

        let more = MLAssetInventorySnapshot.authoritative(next.uids + [missing])
        await index.removeMissingPhotos(from: more, library: 0) { more }
        #expect(try await step(more).deferred == 1)
        guard case .deferred(_, let idle?) = await request(more, admitted: false) else {
            Issue.record("Only the known photo is outstanding")
            return
        }
        #expect(idle.photos == 3 && idle.remaining == 1 && idle.deferred == 1)
        // Removing a completed marker makes a second full inventory scan observable.
        let firstID = uid("first")
        try await index.read { try $0.removePhotos([firstID]) }
        guard case .analysis = await request(more) else {
            Issue.record("The deferred photo must be retried at its deadline")
            return
        }
        let beforeRetry = attempts.value
        #expect(try await step(more).deferred == 1)
        #expect(attempts.value == beforeRetry + 1)
        #expect(try await index.read { try $0.analyzedPhotos() } == [uid("next")])
        await index.close()

        let failing = Set(["x", "y", "z"].map(uid))
        let catalog = RecordingCatalogProvider(MLModelCatalog(entries: [face, search]))
        let harness = try makeHarness(
            catalog: .init(entries: [face, search]), payloads: [searchURL: payload, faceURL: payload],
            assets: [uid("a")], catalogProvider: catalog, catalogRefreshInterval: .zero,
            makeFaceAnalyzer: {
                OneFaceAnalyzer(
                    version: .init(detectorRevision: "r", model: $0.entry.descriptor),
                    failing: failing)
            })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let faces = try #require(harness.faces)
        _ = try await MLModelInstaller(layout: harness.layout, transport: harness.transport).install(face) { _ in }
        await harness.lifecycle.start()
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        await harness.lifecycle.enable(with: search.id)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(try await harness.lifecycle.peopleDirectory().progress == 1)
        harness.assets.setSnapshot(.init(uids: [uid("a")], isAuthoritative: true, sourceRevision: 7))
        #expect(try await harness.lifecycle.peopleDirectory().progress == nil)
        let all = ["x", "y", "z", "b", "a"].map(uid)
        harness.assets.set(all)
        await harness.lifecycle.noteLibraryChanged()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(try await faces.read { try $0.analyzedPhotos() } == [uid("a"), uid("b")])
        let waiting = await harness.lifecycle.currentSnapshot()
        #expect(waiting.permitsAutomaticSuggestionGeneration)
        if case .waiting(let progress) = waiting.indexingState {
            #expect(!progress.hasUnknownWork)
            #expect(progress.deferredWorkUnits == 3 && !progress.isComplete)
        } else {
            Issue.record("Failed photos are still waiting")
        }
        #expect(try await harness.lifecycle.peopleDirectory().progress == 0.4)
        harness.assets.setHydrating(all)
        #expect(try await harness.lifecycle.peopleDirectory().progress == nil)
        harness.assets.set(all)
        await catalog.replace(MLModelCatalog(entries: [search]))
        await harness.lifecycle.noteConditionsChanged()
        #expect(try await harness.lifecycle.peopleDirectory().progress == nil)
        await harness.lifecycle.shutdown()
    }

    @Test func aFailedModelListResumesTheSwitchOnWithRetry() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: []),
            payloads: [url: payload],
            assets: [uid("asset")],
            catalogProvider: FailingOnceCatalogProvider(MLModelCatalog(entries: [entry]))
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enableRecommended(preferredLanguages: ["de-AT"], intent: 1)
        await harness.lifecycle.awaitRecommendedStart()
        let failed = await harness.lifecycle.currentSnapshot()
        #expect(!failed.isEnabled)
        #expect(failed.isStartPending, "the switch stays on while the model list waits for Retry")
        #expect(MLSmartSearchModelPresentation(snapshot: failed).canRetry)
        #expect(try harness.stateStore.load() == nil)

        await harness.lifecycle.retry()

        #expect(try harness.stateStore.load()?.selectedModelID == entry.id)
        #expect(await waitForCompleteIndex(harness, total: 1))
    }

    @Test func turningOffBeforeTheModelListArrivesStartsNothing() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: []),
            payloads: [url: payload],
            assets: [uid("asset")],
            catalogProvider: FailingOnceCatalogProvider(MLModelCatalog(entries: [entry]))
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enableRecommended(preferredLanguages: ["en"], intent: 1)
        await harness.lifecycle.awaitRecommendedStart()
        await harness.lifecycle.cancelRecommendedEnable(intent: 2)
        await harness.lifecycle.retry()
        // A switch-on that reaches the actor after the later switch-off is older and changes nothing.
        let late = await harness.lifecycle.enableRecommended(preferredLanguages: ["en"], intent: 1)

        #expect(!late)
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(!snapshot.isEnabled)
        #expect(!snapshot.isStartPending)
        #expect(snapshot.phase == .disabled)
        #expect(try harness.stateStore.load() == nil)
        #expect(harness.transport.downloadCount == 0)
    }

    @Test func choosingAnotherModelWhileTheFirstDownloadsStopsItAndStartsTheChoice() async throws {
        let small = Data("small".utf8)
        let large = Data("the-larger-model".utf8)
        let (smallEntry, smallURL) = downloadableEntry(id: "small", payload: small)
        let (largeEntry, largeURL) = downloadableEntry(id: "large", payload: large)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [smallEntry, largeEntry]),
            payloads: [smallURL: small, largeURL: large],
            assets: [uid("asset")]
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let transport = harness.transport
        transport.blockNextDownload()

        await harness.lifecycle.start()
        await harness.lifecycle.enableRecommended(preferredLanguages: ["en"], intent: 1)
        #expect(await waitUntil { transport.isBlocked })
        let downloading = await harness.lifecycle.currentSnapshot()
        #expect(downloading.allowsModelChoice, "the first download must not lock the model choice")
        #expect(!downloading.hasActivatedModel)

        await harness.lifecycle.select(largeEntry.id)
        await harness.lifecycle.awaitRecommendedStart()
        #expect(transport.downloadCount == 1, "the first model's download stops; only the choice downloads")

        #expect(await waitForCompleteIndex(harness, total: 1))
        let ready = await harness.lifecycle.currentSnapshot()
        #expect(ready.selectedModelID == largeEntry.id)
        #expect(ready.hasActivatedModel)
        #expect(try harness.stateStore.load()?.selectedModelID == largeEntry.id)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: smallEntry.id).path))
    }

    #if DEBUG
        @Test func aNewRevisionCancelsTheReplacementWhileTheActiveModelKeepsServing() async throws {
            let payload = Data("weights".utf8)
            let newPayload = Data("new weights".utf8)
            let (active, activeURL) = downloadableEntry(id: "serving-model", payload: payload)
            let (newRevision, newRevisionURL) = downloadableEntry(
                id: "serving-model", payload: newPayload, revision: "rev2")
            let (replaced, replacedURL) = downloadableEntry(id: "held-choice", payload: payload)
            let (latest, latestURL) = downloadableEntry(id: "next-choice", payload: payload)
            let catalog = MLModelCatalog(entries: [active, replaced, latest])
            let catalogProvider = RecordingCatalogProvider(catalog)
            let harness = try makeHarness(
                catalog: catalog,
                payloads: [activeURL: payload, newRevisionURL: newPayload, replacedURL: payload, latestURL: payload],
                assets: [uid("asset")], catalogProvider: catalogProvider, catalogRefreshInterval: .zero)
            defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
            await harness.lifecycle.start()
            await harness.lifecycle.enable(with: active.id)
            try #require(await harness.lifecycle.currentSnapshot().hasActivatedModel)

            let gate = ContinuationGate()
            defer { gate.release() }
            let (starts, announceStart) = AsyncStream<Void>.makeStream()
            let (steps, announceStep) = AsyncStream<Bool>.makeStream()
            let (latestMayProceed, announceLatest) = AsyncStream<Void>.makeStream()
            let replacement = Task {
                defer { announceStart.finish() }
                await MLModelInstaller.$beforePublishing.withValue({
                    await withTaskCancellationHandler {
                        announceStart.yield()
                        await gate.wait()
                    } onCancel: {
                        _ = announceStep.yield(true)
                        _ = announceLatest.yield()
                    }
                }) { await harness.lifecycle.select(replaced.id) }
            }
            var start = starts.makeAsyncIterator()
            try #require(await start.next() != nil)

            await catalogProvider.replace(MLModelCatalog(entries: [newRevision, replaced, latest]))
            let refresh = Task {
                defer { announceStep.finish() }
                await MLModelInstaller.$beforePublishing.withValue({ announceStep.yield(false) }) {
                    await harness.lifecycle.noteConditionsChanged()
                }
            }
            var step = steps.makeAsyncIterator()
            let cancelledBeforeRefresh = await step.next()
            let servingDuringRefresh = await harness.lifecycle.currentSnapshot()
            if cancelledBeforeRefresh == true { gate.release() }
            await refresh.value
            #expect(try harness.stateStore.load()?.activatedRevision == "rev2")

            let latestGate = ContinuationGate()
            defer { latestGate.release() }
            let selection = Task {
                defer { announceLatest.finish() }
                await MLModelInstaller.$beforePublishing.withValue({
                    announceLatest.yield()
                    await latestGate.wait()
                }) { await harness.lifecycle.select(latest.id) }
            }
            var latestReady = latestMayProceed.makeAsyncIterator()
            #expect(await latestReady.next() != nil)
            gate.release()
            await replacement.value
            latestGate.release()
            await selection.value

            #expect(cancelledBeforeRefresh == true)
            #expect(servingDuringRefresh.hasActivatedModel)
            #expect(servingDuringRefresh.selectedModelID == active.id)
            #expect(await harness.lifecycle.currentSnapshot().selectedModelID == latest.id)
            let replacedRecord = harness.layout.installRecordURL(for: replaced.id, revision: "rev1")
            #expect(!FileManager.default.fileExists(atPath: replacedRecord.path))
            await harness.lifecycle.shutdown()
        }

        @Test func aNewChoiceCancelsTheReplacementWhileTheActiveModelKeepsServing() async throws {
            let payload = Data("weights".utf8)
            let (active, activeURL) = downloadableEntry(id: "active-model", payload: payload)
            let (replaced, replacedURL) = downloadableEntry(id: "replaced-choice", payload: payload)
            let (latest, latestURL) = downloadableEntry(id: "latest-choice", payload: payload)
            let harness = try makeHarness(
                catalog: MLModelCatalog(entries: [active, replaced, latest]),
                payloads: [activeURL: payload, replacedURL: payload, latestURL: payload], assets: [uid("asset")])
            defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
            await harness.lifecycle.start()
            await harness.lifecycle.enable(with: active.id)
            try #require(await harness.lifecycle.currentSnapshot().hasActivatedModel)

            let gate = ContinuationGate()
            defer { gate.release() }
            let (started, announceStart) = AsyncStream<Void>.makeStream()
            let (steps, announceStep) = AsyncStream<Bool>.makeStream()
            let replacement = Task {
                defer { announceStart.finish() }
                await MLModelInstaller.$beforePublishing.withValue({
                    await withTaskCancellationHandler {
                        announceStart.yield()
                        await gate.wait()
                    } onCancel: {
                        _ = announceStep.yield(true)
                    }
                }) { await harness.lifecycle.select(replaced.id) }
            }
            var starts = started.makeAsyncIterator()
            try #require(await starts.next() != nil)

            let selection = Task {
                defer { announceStep.finish() }
                await MLModelInstaller.$beforePublishing.withValue({ announceStep.yield(false) }) {
                    await harness.lifecycle.select(latest.id)
                }
            }
            var progress = steps.makeAsyncIterator()
            let cancelledReplacement = await progress.next()
            let serving = await harness.lifecycle.currentSnapshot()
            gate.release()
            await replacement.value
            await selection.value

            #expect(cancelledReplacement == true)
            #expect(serving.hasActivatedModel)
            #expect(serving.selectedModelID == active.id)
            let replacedRecord = harness.layout.installRecordURL(for: replaced.id, revision: "rev1")
            #expect(!FileManager.default.fileExists(atPath: replacedRecord.path))
            #expect(await harness.lifecycle.currentSnapshot().selectedModelID == latest.id)
            await harness.lifecycle.shutdown()
        }
    #endif

    @Test(arguments: [false, true])
    func interruptedInstallRecoversAtColdStartWithoutReset(incomplete: Bool) async throws {
        let payload = Data("cold-start-staging".utf8)
        let (entry, url) = downloadableEntry(id: "cold-staging", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [uid("asset")])
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        _ = try MLInterruptedInstallFixture.write(entry: entry, layout: harness.layout, payloads: [url: payload])
        let staging = harness.layout.stagingDirectory(for: entry.id, revision: "rev1")
        if incomplete {
            try payload.prefix(3).write(to: staging.appendingPathComponent("Model.mlmodelc/weights.bin"))
        }
        try harness.stateStore.save(MLSmartSearchPersistentState(isEnabled: true, selectedModelID: entry.id))
        #expect(harness.provider.attemptCount == 0)

        await harness.lifecycle.start()

        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.isEnabled)
        #expect(snapshot.selectedModelID == entry.id)
        #expect(snapshot.hasActivatedModel)
        guard snapshot.hasActivatedModel else {
            await harness.lifecycle.shutdown()
            return
        }
        #expect(!MLSmartSearchModelPresentation(snapshot: snapshot).canRetry)
        #expect(harness.provider.builtCount == 1)
        #expect(harness.transport.downloadCount == (incomplete ? 1 : 0))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(await waitForCompleteIndex(harness, total: 1))
        #expect(!(try await harness.lifecycle.search("anything", limit: 3)).isEmpty)
        await harness.lifecycle.shutdown()
    }

    /// The same catalog entry fails the same way on every attempt, so the person gets the plain installation
    /// failure and no Try again. The failure is not a download or verification problem that a new download could
    /// clear.
    @Test(arguments: [
        MLModelInstallError.licenseProhibitsDistribution,
        .notDownloadable,
        .unsafeArtifactPath("Model.mlmodelc/../escape"),
        .ambiguousModelArtifact,
    ])
    func aFailureThatTheSameEntryAlwaysRepeatsOffersNoRetry(error: MLModelInstallError) async throws {
        let payload = Data("fixed-failure".utf8)
        let (entry, url) = downloadableEntry(id: "fixed-failure", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [uid("asset")],
            transportOverride: ScriptedTransport(payloads: [url: payload], failFirst: [url: 1], failure: error))
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)

        let failed = await harness.lifecycle.currentSnapshot()
        guard case .failed(let failure) = failed.phase else {
            Issue.record("the transfer must fail")
            await harness.lifecycle.shutdown()
            return
        }
        #expect(failure.kind == .installation)
        #expect(!failure.isRetryable)
        let presentation = MLSmartSearchModelPresentation(snapshot: failed)
        #expect(!presentation.canRetry)
        #expect(presentation.statusText == L10n.string("mlsearch.status_failed_installation"))

        await harness.lifecycle.retry()
        #expect(harness.transport.downloadCount == 1, "a Retry that cannot help must not download again")
        await harness.lifecycle.shutdown()
    }

    /// The staging tree on disk is local state: the next attempt can read it differently. The failure is not the
    /// entry's, so the person keeps Try again (the real installer, the real tree check).
    @Test func aStagingTreeThatCannotBeVerifiedKeepsItsRetry() async throws {
        let payload = Data("stray-in-staging".utf8)
        let (entry, url) = downloadableEntry(id: "stray-in-staging", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [uid("asset")],
            transportOverride: ScriptedTransport(payloads: [url: payload], strayFile: "stray.tmp"))
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)

        let failed = await harness.lifecycle.currentSnapshot()
        guard case .failed(let failure) = failed.phase else {
            Issue.record("the install must fail")
            await harness.lifecycle.shutdown()
            return
        }
        #expect(failure.kind == .installation)
        #expect(failure.isRetryable)
        #expect(MLSmartSearchModelPresentation(snapshot: failed).canRetry)
        await harness.lifecycle.shutdown()
    }

    /// The paths of the plan alone make the layout ambiguous, so no new download of the same entry helps: the plan
    /// names two model packages, or it lacks a resource that the entry declares it needs.
    @Test(arguments: [false, true])
    func aLayoutThatThePlanMakesAmbiguousOffersNoRetry(declaresAMissingResource: Bool) async throws {
        let payload = Data("plan-layout".utf8)
        let paths =
            declaresAMissingResource
            ? ["Model.mlmodelc/weights.bin"] : ["First.mlmodelc/weights.bin", "Second.mlmodelc/weights.bin"]
        let urls = paths.map { URL(string: "https://example.test/plan-layout/\($0)")! }
        let items = zip(paths, urls).map { path, url in
            MLModelDownloadPlan.Item(
                url: url,
                artifact: MLModelArtifactSpec(
                    relativePath: path, sha256: sha256(payload), byteCount: Int64(payload.count)))
        }
        let entry = MLModelCatalogEntry(
            id: MLModelID("plan-layout"),
            displayName: "plan-layout",
            family: "Test",
            descriptor: MLModelDescriptor(identifier: "plan-layout", version: 1, embeddingDimension: 4),
            tokenizerID: "t",
            preprocessingID: "p",
            runtimeResourcePaths: declaresAMissingResource ? ["tokenizer.json"] : [],
            license: .mit,
            releaseTrack: .developerOnly,
            estimatedInstalledBytes: Int64(payload.count * paths.count),
            downloadPlan: MLModelDownloadPlan(revision: "rev1", items: items)
        )
        let transport = ScriptedTransport(payloads: Dictionary(uniqueKeysWithValues: urls.map { ($0, payload) }))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [:], assets: [uid("asset")],
            transportOverride: transport)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)

        let failed = await harness.lifecycle.currentSnapshot()
        guard case .failed(let failure) = failed.phase else {
            Issue.record("the install must fail")
            await harness.lifecycle.shutdown()
            return
        }
        #expect(failure.kind == .installation)
        #expect(!failure.isRetryable)
        #expect(!MLSmartSearchModelPresentation(snapshot: failed).canRetry)
        let downloads = transport.downloadCount
        await harness.lifecycle.retry()
        #expect(transport.downloadCount == downloads, "a Retry that cannot help must not download again")
        await harness.lifecycle.shutdown()
    }

    /// A new download can clear these: the bytes, the space or the local files may differ the next time.
    @Test(arguments: [
        (MLModelInstallError.checksumMismatch(artifact: "x"), MLSmartSearchFailure.Kind.verification),
        (.sizeMismatch(artifact: "x", expected: 1, actual: 2), .verification),
        (.artifactMissing("x"), .installation),
        (.installRecordUnreadable, .installation),
    ])
    func aFailureThatANewDownloadCanClearKeepsItsRetry(
        error: MLModelInstallError, kind: MLSmartSearchFailure.Kind
    )
        async throws
    {
        let payload = Data("clearable-failure".utf8)
        let (entry, url) = downloadableEntry(id: "clearable-failure", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [uid("asset")],
            transportOverride: ScriptedTransport(payloads: [url: payload], failFirst: [url: 1], failure: error))
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)

        let failed = await harness.lifecycle.currentSnapshot()
        guard case .failed(let failure) = failed.phase else {
            Issue.record("the transfer must fail")
            await harness.lifecycle.shutdown()
            return
        }
        #expect(failure.kind == kind)
        #expect(failure.isRetryable)
        #expect(MLSmartSearchModelPresentation(snapshot: failed).canRetry)
        await harness.lifecycle.shutdown()
    }

    @Test(arguments: [false, true])
    func interruptedInstallRecoversOnRetryWithoutReset(incomplete: Bool) async throws {
        let payload = Data("retry-staging".utf8)
        let (entry, url) = downloadableEntry(id: "retry-staging", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [uid("asset")],
            transportOverride: ScriptedTransport(
                payloads: [url: payload], failFirst: [url: 1], failure: MLModelInstallError.installRecordUnreadable))
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        let failed = await harness.lifecycle.currentSnapshot()
        guard case .failed(let failure) = failed.phase else {
            Issue.record("the first transfer must fail")
            await harness.lifecycle.shutdown()
            return
        }
        #expect(failure.kind == .installation)
        #expect(failure.isRetryable)
        #expect(MLSmartSearchModelPresentation(snapshot: failed).canRetry)
        #expect(harness.provider.attemptCount == 0, "an incomplete installation never reaches the runtime")
        _ = try MLInterruptedInstallFixture.write(entry: entry, layout: harness.layout, payloads: [url: payload])
        let staging = harness.layout.stagingDirectory(for: entry.id, revision: "rev1")
        if incomplete {
            try payload.prefix(3).write(to: staging.appendingPathComponent("Model.mlmodelc/weights.bin"))
        }

        await harness.lifecycle.retry()

        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.isEnabled)
        #expect(snapshot.hasActivatedModel)
        guard snapshot.hasActivatedModel else {
            await harness.lifecycle.shutdown()
            return
        }
        #expect(!MLSmartSearchModelPresentation(snapshot: snapshot).canRetry)
        #expect(harness.provider.builtCount == 1)
        #expect(harness.transport.downloadCount == (incomplete ? 2 : 1))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(await waitForCompleteIndex(harness, total: 1))
        #expect(!(try await harness.lifecycle.search("anything", limit: 3)).isEmpty)
        await harness.lifecycle.shutdown()
    }

    @Test func aModelChosenDuringTheFirstDownloadSurvivesAFailedDownloadAndARelaunch() async throws {
        let small = Data("small".utf8)
        let large = Data("the-larger-model".utf8)
        let (smallEntry, smallURL) = downloadableEntry(id: "small", payload: small)
        let (largeEntry, largeURL) = downloadableEntry(id: "large", payload: large)
        let catalog = MLModelCatalog(entries: [smallEntry, largeEntry])
        let first = try makeHarness(
            catalog: catalog,
            payloads: [smallURL: small, largeURL: large],
            assets: [uid("asset")],
            failFirst: [largeURL: 1]
        )
        defer { try? FileManager.default.removeItem(at: first.layout.rootDirectory) }
        first.transport.blockNextDownload()

        await first.lifecycle.start()
        await first.lifecycle.enableRecommended(preferredLanguages: ["en"], intent: 1)
        #expect(await waitUntil { first.transport.isBlocked })
        await first.lifecycle.select(largeEntry.id)
        await first.lifecycle.awaitRecommendedStart()

        // The choice's download failed; the choice itself is stored and shown, not the stopped first model.
        let failed = await first.lifecycle.currentSnapshot()
        #expect(failed.selectedModelID == largeEntry.id)
        #expect(try first.stateStore.load()?.selectedModelID == largeEntry.id)
        await first.lifecycle.shutdown()

        let second = try makeHarness(
            catalog: catalog,
            payloads: [smallURL: small, largeURL: large],
            assets: [uid("asset")],
            root: first.layout.rootDirectory,
            stateStoreOverride: first.stateStore,
            storeProviderOverride: first.storeProvider
        )
        await second.lifecycle.start()

        #expect(await waitForCompleteIndex(second, total: 1))
        #expect(await second.lifecycle.currentSnapshot().selectedModelID == largeEntry.id)
    }

    @Test func aRetiredModelKeepsWorkingAfterARelaunchButIsNeverChosenAgain() async throws {
        let payloadA = Data("model-a".utf8)
        let payloadB = Data("model-b".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let payloads = [urlA: payloadA, urlB: payloadB]
        let first = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: payloads,
            assets: [uid("asset")],
            allowsDeveloperModels: false
        )
        defer { try? FileManager.default.removeItem(at: first.layout.rootDirectory) }
        await first.lifecycle.start()
        await first.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(first, total: 1))
        await first.lifecycle.shutdown()

        // The next catalog retires model A. The person who uses it keeps search after the relaunch.
        let second = try makeHarness(
            catalog: MLModelCatalog(entries: [retired(entryA), entryB]),
            payloads: payloads,
            assets: [uid("asset")],
            allowsDeveloperModels: false,
            root: first.layout.rootDirectory,
            stateStoreOverride: first.stateStore,
            storeProviderOverride: first.storeProvider
        )
        await second.lifecycle.start()
        #expect(await waitForCompleteIndex(second, total: 1))
        let kept = await second.lifecycle.currentSnapshot()
        #expect(kept.selectedModelID == entryA.id)
        #expect(kept.availableModels.map(\.id) == [entryA.id, entryB.id], "the current choice stays visible")
        #expect(second.transport.downloadCount == 0, "the relaunch downloads nothing")

        // Moving to another model works; moving back to the retired one does not.
        await second.lifecycle.select(entryB.id)
        #expect(await waitForCompleteIndex(second, total: 1))
        #expect(await second.lifecycle.currentSnapshot().availableModels.map(\.id) == [entryB.id])
        await second.lifecycle.select(entryA.id)
        #expect(await second.lifecycle.currentSnapshot().selectedModelID == entryB.id)
        await second.lifecycle.shutdown()
    }

    @Test func aCatalogRefreshThatRetiresTheActiveModelKeepsItActive() async throws {
        let payloadA = Data("model-a".utf8)
        let payloadB = Data("model-b".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let catalogProvider = RecordingCatalogProvider(MLModelCatalog(entries: [entryA, entryB]))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: [urlA: payloadA, urlB: payloadB],
            assets: [uid("asset")],
            allowsDeveloperModels: false,
            catalogProvider: catalogProvider,
            catalogRefreshInterval: .zero
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: 1))
        let sessionsBefore = harness.provider.builtCount

        await catalogProvider.replace(MLModelCatalog(entries: [retired(entryA), entryB]))
        await harness.lifecycle.noteConditionsChanged()

        #expect(
            await waitUntil {
                await harness.lifecycle.currentSnapshot().availableModels.contains {
                    $0.id == entryA.id && $0.isRetired
                }
            })
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.selectedModelID == entryA.id)
        guard case .ready = snapshot.phase else {
            Issue.record("search must stay ready, not ask for a new model: \(snapshot.phase)")
            return
        }
        #expect(harness.provider.builtCount == sessionsBefore, "the active model is neither reloaded nor dropped")
        await harness.lifecycle.shutdown()
    }

    private func pausedCatalog(_ entries: [MLModelCatalogEntry]) -> MLModelCatalog {
        MLModelCatalog(entries: entries, mlFeatures: .paused(.smartSearch, notice: ["en": "Paused"]))
    }

    @Test func smartSearchThatIsOffReadsTheCatalogOnlyWhileItsSettingsAreOpen() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let catalogProvider = RecordingCatalogProvider(pausedCatalog([entry]))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: []), payloads: [url: payload], assets: [uid("asset")],
            catalogProvider: catalogProvider, catalogRefreshInterval: .zero)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.noteConditionsChanged()
        #expect(await catalogProvider.requestCount == 0, "no request at launch or foreground while off")
        #expect(await !harness.lifecycle.currentSnapshot().hasVerifiedCatalog)

        await harness.lifecycle.noteSettingsVisible()
        #expect(await catalogProvider.requestCount == 1)
        let paused = await harness.lifecycle.currentSnapshot()
        #expect(paused.hasVerifiedCatalog)
        #expect(paused.mlFeature != .available)
        #expect(await !harness.lifecycle.enableRecommended(preferredLanguages: ["en"], intent: 1))
        await harness.lifecycle.enable(with: entry.id)
        #expect(await !harness.lifecycle.currentSnapshot().isEnabled)
        #expect(harness.transport.downloadCount == 0)

        // A later catalog without the pause makes the switch usable again.
        await catalogProvider.replace(MLModelCatalog(entries: [entry]))
        await harness.lifecycle.noteSettingsVisible()
        #expect(await harness.lifecycle.currentSnapshot().mlFeature == .available)
        #expect(await harness.lifecycle.enableRecommended(preferredLanguages: ["en"], intent: 2))
        await harness.lifecycle.awaitRecommendedStart()
        #expect(await waitForCompleteIndex(harness, total: 1))
        await harness.lifecycle.shutdown()
    }

    @Test func aVerifiedCopyFromAnEarlierReadServesTheGateWithoutARequest() async throws {
        let (entry, _) = downloadableEntry(id: "model", payload: Data("model".utf8))
        let catalogProvider = RecordingCatalogProvider(MLModelCatalog(entries: [entry]), cached: pausedCatalog([entry]))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: []), payloads: [:], assets: [], catalogProvider: catalogProvider)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()

        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.hasVerifiedCatalog)
        #expect(snapshot.mlFeature != .available)
        #expect(await catalogProvider.requestCount == 0)
        await harness.lifecycle.shutdown()
    }

    @Test func aPauseThatArrivesDuringASwitchOnStopsItBeforeAnyDownload() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let catalogProvider = RecordingCatalogProvider(MLModelCatalog(entries: [entry]))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: []), payloads: [url: payload], assets: [uid("asset")],
            catalogProvider: catalogProvider, catalogRefreshInterval: .zero)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.noteSettingsVisible()

        // The switch-on reads the list again and finds the pause there.
        await catalogProvider.replace(pausedCatalog([entry]))
        #expect(await harness.lifecycle.enableRecommended(preferredLanguages: ["en"], intent: 1))
        await harness.lifecycle.awaitRecommendedStart()

        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(!snapshot.isEnabled)
        #expect(snapshot.phase == .disabled)
        #expect(!snapshot.isStartPending)
        #expect(harness.transport.downloadCount == 0)
        await harness.lifecycle.shutdown()
    }

    @Test func aPauseKeepsTheRunningIndexAndStartsNoDownload() async throws {
        let payload = Data("model".utf8)
        let update = Data("model-update".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let (updated, updateURL) = downloadableEntry(id: "model", payload: update, revision: "rev2")
        let catalogProvider = RecordingCatalogProvider(MLModelCatalog(entries: [entry]))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload, updateURL: update],
            assets: [uid("asset")], catalogProvider: catalogProvider, catalogRefreshInterval: .zero)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(await waitForCompleteIndex(harness, total: 1))
        let sessionsBefore = harness.provider.builtCount

        // A weight update in the same catalog as the pause waits for the pause to end.
        await catalogProvider.replace(pausedCatalog([updated]))
        await harness.lifecycle.noteConditionsChanged()

        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.mlFeature != .available)
        #expect(snapshot.isEnabled)
        #expect(snapshot.isSearchAvailable, "the running index keeps serving")
        #expect(!snapshot.allowsModelChoice)
        if case .ready = snapshot.phase {} else { Issue.record("search must stay ready: \(snapshot.phase)") }
        #expect(harness.transport.downloadCount == 1, "no download starts while the catalog pauses Smart Search")
        #expect(harness.provider.builtCount == sessionsBefore)
        await harness.lifecycle.shutdown()
    }

    @Test func aChoiceWaitsUntilAFailedSwitchCleanupIsRetried() async throws {
        let payloadA = Data("model-a".utf8)
        let payloadB = Data("model-b".utf8)
        let payloadC = Data("model-c".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let (entryC, urlC) = downloadableEntry(id: "model-c", payload: payloadC)
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let flaky = FlakyStateStore(layout: MLModelInstallLayout(rootDirectory: rootDir))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB, entryC]),
            payloads: [urlA: payloadA, urlB: payloadB, urlC: payloadC],
            assets: [uid("asset")],
            root: rootDir,
            stateStoreOverride: flaky
        )
        defer { try? FileManager.default.removeItem(at: rootDir) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: 1))
        // The journal to B is written, but committing its cleanup fails: the switch stays journaled.
        flaky.setFailing(where: { $0.pendingOperation == nil && $0.selectedModelID == entryB.id })
        await harness.lifecycle.select(entryB.id)
        #expect(try flaky.load()?.pendingOperation == .switchModel(from: entryA.id, to: entryB.id))

        let blocked = await harness.lifecycle.currentSnapshot()
        #expect(!MLSmartSearchPresentation(snapshot: blocked).presentsAsReady)
        #expect(MLSmartSearchPresentation(snapshot: blocked).canRetry)
        #expect(!blocked.allowsModelChoice)
        await harness.lifecycle.select(entryC.id)

        let stored = try #require(try flaky.load())
        #expect(stored.pendingOperation == .switchModel(from: entryA.id, to: entryB.id), "the journal stays intact")
        #expect(stored.selectedModelID == entryB.id)
        #expect(harness.transport.downloadCount == 2, "the choice waits instead of downloading")

        // A developer install waits too, so the failure and its Retry stay visible.
        let artifact = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-dev-artifact-\(UUID().uuidString)", isDirectory: true)
        let model = artifact.appendingPathComponent("Test.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: model.appendingPathComponent("model.bin"))
        defer { try? FileManager.default.removeItem(at: artifact) }
        await harness.lifecycle.installDeveloperModel(from: artifact, for: entryC.id)
        guard case .failed(let failure) = await harness.lifecycle.currentSnapshot().phase else {
            Issue.record("the failed switch must stay visible")
            return
        }
        #expect(failure.isRetryable)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entryC.id).path))
    }

    @Test func enablingAgainSwitchesToTheChosenModel() async throws {
        let payloadA = Data("model-a".utf8)
        let payloadB = Data("model-b".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: [urlA: payloadA, urlB: payloadB],
            assets: [uid("asset")]
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: 1))

        await harness.lifecycle.enable(with: entryB.id)
        #expect(await waitUntil { await harness.lifecycle.currentSnapshot().selectedModelID == entryB.id })
        #expect(await waitForCompleteIndex(harness, total: 1))
        #expect(harness.storeProvider.store.count(for: entryA.descriptor) == 0)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entryA.id).path))
    }

    @Test func modelThatDoesNotFitReportsTheSpaceAndRetriesAfterSpaceIsFreed() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let nativeOnly = uid("asset")
        let nativeSearch = RecordingNativeSearch(results: [nativeOnly])
        let freeSpace = FreeSpace(0)
        let runtime = LibraryRuntimeState()
        let required = Int64(payload.count) + MLModelInstaller.storageReserveBytes
        // Between equal capacity samples, the installer can see an actual shortage.
        runtime.publishStorageCapacity(required)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]),
            payloads: [url: payload],
            assets: [nativeOnly],
            nativeSearch: nativeSearch,
            runtime: runtime,
            freeSpace: freeSpace
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(
            await waitUntil {
                guard case .failed(let failure) = await harness.lifecycle.currentSnapshot().phase else { return false }
                return failure.kind == .insufficientStorage && failure.isRetryable && failure.requiredBytes == required
            })
        #expect(harness.transport.downloadCount == 0)
        // Text search keeps working while the model waits for space.
        #expect(await waitUntil { await harness.lifecycle.currentSnapshot().isSearchAvailable })
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text, limit: 5) == [nativeOnly])

        let blocked = await harness.lifecycle.currentSnapshot()
        #expect(!MLSmartSearchPresentation(snapshot: blocked).canRetry)
        #expect(!MLSmartSearchModelPresentation(snapshot: blocked).canRetry)
        let settings = Task { await harness.lifecycle.observeConnectionInSettings() }
        settings.cancel()
        await settings.value
        let recovery = await harness.lifecycle.snapshots()
        freeSpace.value = required
        runtime.publishStorageCapacity(required)
        try #require(await waitForCompleteIndex(harness, total: 1))
        // Clear the storage failure before preparation can publish another status while resuming.
        #expect(await recovery.first { $0.phase.isBusy }?.phase == .preparingModel)
        try #require(try harness.stateStore.load()?.activatedRevision != nil)
    }

    @Test func nativeIndexingRunsWhileTheModelDownloads() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let assets = [uid("a"), uid("b")]
        let nativeSearch = RecordingNativeSearch(results: [])
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]),
            payloads: [url: payload],
            assets: assets,
            nativeSearch: nativeSearch
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let transport = harness.transport
        transport.blockNextDownload()

        await harness.lifecycle.start()
        let enable = Task { await harness.lifecycle.enable(with: entry.id) }
        #expect(await waitUntil { transport.isBlocked })
        #expect(
            await waitUntil { Set(nativeSearch.indexedUIDs) == Set(assets) },
            "text indexing must not wait for the model")

        transport.releaseBlockedDownload()
        await enable.value
        #expect(await waitForCompleteIndex(harness, total: assets.count))
    }

    @Test func interruptedRequestsKeepTheirWorkOpen() async throws {
        let photo = uid("receipt")
        let local = localModelEntry()
        let context = try #require(
            CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = CoreMLSourceImage(cgImage: try #require(context.makeImage()))
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "fixture", capabilitySnapshot: capabilitySnapshot(kinds: [.textRecognition]))
        for interruption in [CancellationError() as any Error, VisionError.requestCancelled("interrupted")] {
            let calls = CommitCounter()
            let executor = AppleVisionPipelineExecutor(imageSource: CachedThumbnailMLImageSource(load: { _ in image }))
            {
                _, _ in
                calls.increment()
                if calls.value == 1 { throw interruption }
                return [.textRecognition: .init(payload: Data("receipt".utf8), normalizedSearchTokens: ["receipt"])]
            }
            let native = MLNativeSearchRuntime(
                configuration: configuration, store: InMemoryMLDerivedPipelineStore(), executor: executor)
            let harness = try makeHarness(
                catalog: .init(entries: [local]), payloads: [:], assets: [photo],
                nativeSearchFactoryOverride: { native })
            defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
            harness.governor.set(false)
            await harness.lifecycle.start()
            await harness.lifecycle.enable(with: local.id)
            #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
            harness.governor.set(true)
            #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
            #expect(calls.value == 2)
            #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text, limit: 1) == [photo])
            await harness.lifecycle.shutdown()
        }
    }

    @Test func nativeIndexServesSearchWhileTheModelIsNotInstalled() async throws {
        let local = localModelEntry()
        let assets = [uid("a"), uid("b"), uid("c")]
        let nativeOnly = assets[0]
        let reported = ContinuationGate()
        let nativeSearch = RecordingNativeSearch(results: [nativeOnly], afterProgressReport: { await reported.wait() })
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [local]),
            payloads: [:],
            assets: assets,
            nativeSearch: nativeSearch, makeFaceAnalyzer: { _ in throw FaceStoreError.unavailable }
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        await harness.lifecycle.enable(with: local.id)

        await reported.waitForEntry()
        // The last counter arrives before the library reconciliation can finish.
        for await state in await harness.lifecycle.snapshots() {
            if case .indexing(let progress) = state.indexingState, progress.settledWorkUnits == assets.count { break }
        }
        await harness.lifecycle.setFaceRecognition(false, intent: 2)
        let reconciling = await harness.lifecycle.currentSnapshot()
        let presentation = MLSmartSearchPresentation(snapshot: reconciling)
        #expect(!presentation.presentsAsReady)
        #expect(presentation.progressFraction != 1)
        #expect(!reconciling.permitsAutomaticSuggestionMetadata)
        reported.release()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(nativeSearch.indexCount == 1, "Turning faces off must keep the completed text recognition")
        #expect(Set(nativeSearch.indexedUIDs) == Set(assets))
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.isEnabled)
        #expect(snapshot.selectedModelID == local.id)
        #expect(snapshot.phase == .notInstalled(downloadable: false))
        #expect(snapshot.isSearchAvailable)
        #expect(harness.transport.downloadCount == 0)
        if case .ready(let progress) = snapshot.indexingState {
            #expect(progress.isComplete)
        } else {
            Issue.record("native-only indexing must reach the aggregate ready state")
        }
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text, limit: 5) == [nativeOnly])
        await harness.lifecycle.shutdown()
    }

    @Test func nativeReconciliationIsRefusedWhenTheInventoryStopsBeingAuthoritativeDuringThePass() async throws {
        let kept = uid("kept")
        let removed = uid("removed")
        let trigger = InventoryChangeTrigger()
        let nativeSearch = RecordingNativeSearch(results: [], beforeAuthorization: { trigger.fire() })
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [localModelEntry()]),
            payloads: [:],
            assets: [kept, removed],
            nativeSearch: nativeSearch
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: localModelEntry().id)
        #expect(await waitUntil { nativeSearch.indexCount == 1 && nativeSearch.indexedUIDs.count == 2 })

        // The pass starts on an authoritative inventory that no longer lists `removed`; the host loses
        // authority before the pass asks to delete. The live recheck must refuse the deletion.
        let assets = harness.assets
        trigger.arm { assets.setHydrating([kept]) }
        harness.assets.set([kept])
        await harness.lifecycle.noteLibraryChanged()
        #expect(await waitUntil { nativeSearch.indexCount == 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(Set(nativeSearch.indexedUIDs) == [kept, removed])
    }

    @Test(arguments: [false, true])
    func savedSearchWaitsForAdmissionAndResumesNativeWork(selected: Bool) async throws {
        let photo = uid("existing")
        let native = RecordingNativeSearch(results: [photo])
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let initialTime = MLSmartSearchLifecycle.Configuration().retryNow()
        let minutes = CommitCounter()
        let attempts = CommitCounter()
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [url: payload], assets: [photo],
            retryNow: { initialTime + .seconds(60 * minutes.value) },
            nativeSearchFactoryOverride: {
                attempts.increment()
                return selected && attempts.value <= 2 ? nil : native
            },
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        try harness.stateStore.save(.init(isEnabled: true, selectedModelID: selected ? entry.id : nil))
        harness.governor.set(false)
        await harness.lifecycle.start()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(!MLSmartSearchPresentation(snapshot: snapshot).presentsAsReady)
        if case .waiting(let progress) = snapshot.indexingState {
            #expect(progress.hasUnknownWork)
        } else {
            Issue.record("Native indexing has not started yet")
        }
        #expect(native.indexCount == 0 && attempts.value == 0)
        harness.governor.set(true)
        await harness.lifecycle.noteConditionsChanged()
        if selected {
            for attempt in 1...2 {
                await harness.lifecycle.noteSettingsVisible()
                await harness.lifecycle.noteConditionsChanged()
                #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
                let failed = await harness.lifecycle.currentSnapshot()
                if case .failed(let failure) = failed.indexingState {
                    #expect(failure.kind == .storage)
                } else {
                    Issue.record("An attempted open failed")
                }
                #expect(!MLSmartSearchPresentation(snapshot: failed).presentsAsReady)
                #expect(failed.permitsAutomaticSuggestionMetadata)
                #expect(harness.provider.embedder.totalCalls == 1)
                #expect(attempts.value == attempt && native.indexCount == 0)
                minutes.increment()
                await harness.lifecycle.noteConditionsChanged()
            }
        }
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(native.indexedUIDs == [photo])
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text) == [photo])
        await harness.lifecycle.shutdown()
    }

    @Test func completedNativeBackendIndexesHydratingScopeWithoutReconcilingStoredRows() async throws {
        let existing = uid("existing")
        let nativeSearch = RecordingNativeSearch(results: [], initiallyIndexed: [existing])
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: []),
            payloads: [:],
            assets: [existing],
            nativeSearch: nativeSearch
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        harness.assets.beginHydration()
        try harness.stateStore.save(MLSmartSearchPersistentState(isEnabled: true))

        await harness.lifecycle.start()
        try await Task.sleep(for: .milliseconds(100))

        #expect(nativeSearch.indexCount == 1)
        #expect(nativeSearch.indexedUIDs == [existing])

        harness.assets.set([existing])
        await harness.lifecycle.noteLibraryChanged()
        #expect(
            await waitUntil {
                nativeSearch.indexCount == 2 && nativeSearch.indexedUIDs == [existing]
            })
    }

    @Test func semanticDownloadFailureDoesNotDisableCompletedNativeSearch() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let nativeOnly = uid("asset")
        let nativeSearch = RecordingNativeSearch(results: [nativeOnly])
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]),
            payloads: [url: payload],
            assets: [uid("asset")],
            failFirst: [url: 1],
            nativeSearch: nativeSearch
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(
            await waitUntil {
                guard nativeSearch.indexedUIDs.count == 1 else { return false }
                return await harness.lifecycle.currentSnapshot().isSearchAvailable
            })
        #expect(
            await waitUntil {
                if case .failed(let failure) = await harness.lifecycle.currentSnapshot().phase {
                    return failure.kind == .download
                }
                return false
            })

        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.isSearchAvailable)
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text, limit: 5) == [nativeOnly])
    }

    @Test func persistedSemanticSelectionDoesNotGateNativeSearchWhenCatalogRefreshFails() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-lifecycle-tests-\(UUID().uuidString)", isDirectory: true)
        let layout = MLModelInstallLayout(rootDirectory: root)
        let stateStore = FileMLSmartSearchStateStore(layout: layout)
        try stateStore.save(
            MLSmartSearchPersistentState(
                isEnabled: true,
                selectedModelID: entry.id
            ))
        let nativeOnly = uid("asset")
        let nativeSearch = RecordingNativeSearch(results: [nativeOnly])
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]),
            payloads: [url: payload],
            assets: [uid("asset")],
            root: root,
            stateStoreOverride: stateStore,
            catalogProvider: FailingCatalogProvider(),
            nativeSearch: nativeSearch
        )
        defer { try? FileManager.default.removeItem(at: root) }

        await harness.lifecycle.start()

        #expect(
            await waitUntil {
                guard nativeSearch.indexedUIDs.count == 1 else { return false }
                return await harness.lifecycle.currentSnapshot().isSearchAvailable
            })
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.isSearchAvailable)
        if case .failed(let failure) = snapshot.phase {
            #expect(failure.kind == .catalog)
        } else {
            Issue.record("catalog failure must remain visible without disabling native search")
        }
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text, limit: 5) == [nativeOnly])
    }

    @Test func coldStartRecoversVerifiedLocalSemanticModelWhenCatalogRefreshFails() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-lifecycle-local-recovery-\(UUID().uuidString)", isDirectory: true)
        let layout = MLModelInstallLayout(rootDirectory: root)
        let stateStore = FileMLSmartSearchStateStore(layout: layout)
        try stateStore.save(
            MLSmartSearchPersistentState(
                isEnabled: true,
                selectedModelID: entry.id
            ))
        let installTransport = ScriptedTransport(payloads: [url: payload])
        _ = try await MLModelInstaller(layout: layout, transport: installTransport).install(entry) { _ in }

        let assets = [uid("asset")]
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]),
            payloads: [url: payload],
            assets: assets,
            root: root,
            stateStoreOverride: stateStore,
            catalogProvider: FailingCatalogProvider()
        )
        defer { try? FileManager.default.removeItem(at: root) }

        await harness.lifecycle.start()

        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(harness.provider.builtCount == 1)
        #expect(harness.transport.downloadCount == 0)
        #expect(try stateStore.load()?.activatedRevision == "rev1")
    }

    @Test func selectingOptionalModelDownloadsInstallsAndIndexesToCompletion() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let assets = (0..<20).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: assets)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        #expect(await harness.lifecycle.currentSnapshot().phase == .disabled)

        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))

        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.isEnabled)
        #expect(snapshot.selectedModelID == entryA.id)
        #expect(snapshot.isSearchAvailable)
        #expect(snapshot.installedModelBytes == Int64(payload.count))
        #expect(harness.storeProvider.store.count(for: entryA.descriptor) == assets.count)
        // Every asset embedded exactly once.
        #expect(harness.provider.embedder.totalCalls == assets.count)

        // Search returns epoch-consistent results.
        let results = try await harness.lifecycle.search("anything", limit: 5)
        #expect(results.descriptor == entryA.descriptor)
        #expect(!results.isEmpty)
    }

    @Test func backgroundExecutionWindowIndexesWithReducedCacheBudget() async throws {
        let runtimeState = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(executionOpportunity: .backgroundPermitted))
        await MainActor.run {
            MemoryPressureGovernor(runtimeState: runtimeState).update(MemoryConditions(isBackgrounded: true))
        }
        let coordinator = LibraryResourceCoordinator(runtimeState: runtimeState)
        let budget = await coordinator.budget(for: LibraryWorkRequest(workload: .mlIndexing, intent: .automatic))
        try #require(budget.isAdmitted)
        let payload = Data("background-model".utf8)
        let (entry, url) = downloadableEntry(id: "background-model", payload: payload)
        let photo = uid("background-photo")
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [photo],
            resourceCoordinator: coordinator
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.setIndexingExecutionAllowed(false)
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(harness.provider.embedder.totalCalls == 0)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)

        await harness.lifecycle.setIndexingExecutionAllowed(true)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(harness.provider.embedder.callCount(photo) == 1)
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == 1)
        #expect(runtimeState.snapshot().memoryBudgetTier == .reduced)
        await harness.lifecycle.shutdown()
        let metrics = await coordinator.metrics()
        #expect(metrics.permitsAcquired > 0)
        #expect(metrics.permitsAcquired == metrics.permitsReleased)
    }

    @Test func executionWindowsReuseOneIndexAndRespectPendingLibraryChanges() async throws {
        let payload = Data("background-model".utf8)
        let (entry, url) = downloadableEntry(id: "background-model", payload: payload)
        let first = uid("first")
        let second = uid("second")
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [first])
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.setIndexingExecutionAllowed(false)
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)

        #expect(harness.provider.embedder.totalCalls == 0)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(await harness.lifecycle.currentSnapshot().isEnabled)
        await harness.lifecycle.setIndexingExecutionAllowed(true)
        async let firstWindow = harness.lifecycle.performBackgroundCatchUp()
        async let secondWindow = harness.lifecycle.performBackgroundCatchUp()
        let windows = await (firstWindow, secondWindow)
        #expect(windows.0 == .complete)
        #expect(windows.1 == .complete)
        #expect(harness.provider.embedder.callCount(first) == 1)

        harness.assets.set([first, second])
        await harness.lifecycle.noteLibraryChanged()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == 2)
        #expect(harness.provider.embedder.callCount(first) == 1)
        #expect(harness.provider.embedder.callCount(second) == 1)
        await harness.lifecycle.shutdown()
    }

    @MainActor @Test func theIndexRunsInTheBackgroundOnlyWhileAWindowIsOpen() async throws {
        let payload = Data("background-model".utf8)
        let (entry, url) = downloadableEntry(id: "background-model", payload: payload)
        let first = uid("first")
        let second = uid("second")
        let released = Completion()
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [first],
            releaseDerivedResources: { released.mark() })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let windows = MLSmartSearchExecutionWindows(lifecycle: harness.lifecycle, isForeground: false)
        await harness.lifecycle.start()
        await windows.setForeground(false)()
        await harness.lifecycle.enable(with: entry.id)
        #expect(harness.provider.embedder.totalCalls == 0, "no window is open")

        await harness.provider.embedder.blockNextEmbedding()
        let expired = Task { await windows.runWindow() }
        await harness.provider.embedder.waitUntilEmbeddingStarted()
        expired.cancel()
        #expect(await expired.value == .interrupted)
        #expect(!released.isDone, "the running step still owns the model")
        await harness.provider.embedder.releaseEmbedding()
        await windows.setForeground(false)()
        #expect(released.isDone, "the expired window released the model after the step ended")

        #expect(await windows.runWindow() == .ran)
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == 1)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred, "the closed window ends the index")

        // The person opens the app while a window runs: its end leaves the index running.
        harness.assets.set([first, second])
        await harness.lifecycle.noteLibraryChanged()
        async let window = windows.runWindow()
        windows.setForeground(true)
        _ = await window
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(harness.provider.embedder.callCount(second) == 1)
        await harness.lifecycle.shutdown()
    }

    /// iOS starts the app without a scene: the index is on, but the photo library is not loaded yet.
    @MainActor @Test func aWindowOfABackgroundLaunchIndexesThePhotosThatLoadDuringIt() async throws {
        let payload = Data("background-model".utf8)
        let (entry, url) = downloadableEntry(id: "background-model", payload: payload)
        let photo = uid("photo")
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [photo])
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        harness.assets.beginHydration()
        let windows = MLSmartSearchExecutionWindows(lifecycle: harness.lifecycle, isForeground: false)
        await harness.lifecycle.start()
        await windows.setForeground(false)()
        await harness.lifecycle.enable(with: entry.id)
        let scheduler = BackgroundWorkScheduler(runtimeState: LibraryRuntimeState())
        scheduler.accountStarted(
            [BackgroundWorkUnit(.searchIndex, state: { _ in .ready }, run: { _ in await windows.runWindow() })]
        ) {
            harness.assets.set([photo])
            await harness.lifecycle.noteLibraryChanged()
        }

        #expect(await scheduler.run(.smartSearch) == .ran)
        #expect(harness.provider.embedder.callCount(photo) == 1)

        harness.assets.beginHydration()
        await harness.lifecycle.noteLibraryChanged()
        scheduler.accountStarted([
            BackgroundWorkUnit(.searchIndex, state: { _ in .ready }, run: { _ in await windows.runWindow() })
        ])
        #expect(await scheduler.run(.smartSearch) == .notNeeded, "an unhydrated library offers no work on this visit")
        #expect(await harness.lifecycle.restoredEnablement == true, "this visit cannot turn Smart Search off")
        await harness.lifecycle.shutdown()
    }

    @Test(arguments: [(1, 1, 1), (2, 1, 1), (1, 2, 1), (1, 1, 2)])
    func backgroundCatchUpYieldsToPolicyWithoutDisablingSearch(faces: Int, semantic: Int, vision: Int) async throws {
        let payload = Data("background-model".utf8)
        let (entry, url) = downloadableEntry(id: "background-model", payload: payload)
        let (face, faceURL) = faceEntry(payload: payload)
        let assets = [uid("first"), uid("next")]
        let attempts = CommitCounter()
        let native = RecordingNativeSearch(results: [], releasedInputs: vision)
        let harness = try makeHarness(
            catalog: .init(entries: [entry, face]), payloads: [url: payload, faceURL: payload], assets: assets,
            closedGateRecheckDelay: .seconds(60), nativeSearch: native,
            makeFaceAnalyzer: {
                OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) {
                    attempts.increment()
                    if attempts.value <= faces { throw CancellationError() }
                }
            })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        _ = try await MLModelInstaller(layout: harness.layout, transport: harness.transport).install(face) { _ in }
        harness.governor.set(false)
        await harness.lifecycle.start()
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        await harness.lifecycle.enable(with: entry.id)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(harness.provider.embedder.totalCalls == 0)
        #expect(await harness.lifecycle.currentSnapshot().isEnabled)
        harness.provider.embedder.interruptNext(semantic)
        harness.governor.set(true)
        if max(faces, semantic, vision) == 2 {
            #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
            #expect(harness.storeProvider.store.count(for: entry.descriptor) == (semantic == 2 ? 0 : assets.count))
            #expect(try await harness.faces?.read { try $0.analyzedPhotos() } == (faces == 2 ? [] : Set(assets)))
            #expect(native.indexedUIDs == (vision == 2 ? [] : assets))
        }
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == assets.count)
        #expect(try await harness.faces?.read { try $0.analyzedPhotos() } == Set(assets))
        #expect(native.indexedUIDs == assets)
        await harness.lifecycle.shutdown()
    }

    @Test func executionReopensTheSelectedModelWhenNativeSearchAlreadyExists() async throws {
        let payload = Data("resume-model".utf8)
        let (entry, url) = downloadableEntry(id: "resume-model", payload: payload)
        let photo = uid("photo")
        let native = RecordingNativeSearch(results: [photo])
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [photo],
            nativeSearchFactoryOverride: { native })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        harness.provider.failNext()
        await harness.lifecycle.enable(with: entry.id)
        #expect(harness.provider.builtCount == 0)
        await harness.lifecycle.setIndexingExecutionAllowed(false)
        await harness.lifecycle.setIndexingExecutionAllowed(true)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(harness.provider.builtCount == 1)
        #expect(harness.provider.embedder.callCount(photo) == 1)
        #expect(native.shutdownCount == 0)
        await harness.lifecycle.shutdown()
    }

    @Test func cancellingOneBackgroundWaiterDoesNotCancelSharedIndexing() async throws {
        let payload = Data("background-model".utf8)
        let (entry, url) = downloadableEntry(id: "background-model", payload: payload)
        let photo = uid("photo")
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [photo])
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.provider.embedder.blockNextEmbedding()
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        await harness.provider.embedder.waitUntilEmbeddingStarted()
        let cancelledWindow = Task { await harness.lifecycle.performBackgroundCatchUp() }
        let survivingWindow = Task { await harness.lifecycle.performBackgroundCatchUp() }
        cancelledWindow.cancel()
        #expect(await cancelledWindow.value == .cancelled)
        await harness.provider.embedder.releaseEmbedding()
        #expect(await survivingWindow.value == .complete)
        #expect(harness.provider.embedder.callCount(photo) == 1)
        await harness.lifecycle.shutdown()
    }

    @Test(arguments: [false, true])
    func closingExecutionJoinsTheQuantumAndResumesWithoutReindexingSettledAssets(
        foregroundDuringDrain: Bool
    ) async throws {
        let payload = Data("background-model".utf8)
        let (entry, url) = downloadableEntry(id: "background-model", payload: payload)
        let first = uid("first")
        let second = uid("second")
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [first])
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        await harness.provider.embedder.blockNextEmbedding()
        harness.assets.set([first, second])
        await harness.lifecycle.noteLibraryChanged()
        await harness.provider.embedder.waitUntilEmbeddingStarted()
        let closing = Task { await harness.lifecycle.setIndexingExecutionAllowed(false) }
        #expect(await waitUntil { harness.provider.embedder.cancellationCount > 0 })
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == 1)
        if foregroundDuringDrain { await harness.lifecycle.setIndexingExecutionAllowed(true) }
        await harness.provider.embedder.releaseEmbedding()
        await closing.value
        if !foregroundDuringDrain {
            #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
            await harness.lifecycle.setIndexingExecutionAllowed(true)
        }
        #expect(await harness.lifecycle.currentSnapshot().isEnabled)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == 2)
        #expect(harness.provider.embedder.callCount(first) == 1)
        await harness.lifecycle.shutdown()
    }

    @Test func searchBecomesAvailableAfterFirstDurableIndexChunk() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let assets = (0..<80).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: assets
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        harness.provider.embedder.setDelay(.milliseconds(5))

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(
            await waitUntil {
                let snapshot = await harness.lifecycle.currentSnapshot()
                guard case .indexing = snapshot.phase else { return false }
                return snapshot.isSearchAvailable
            })
        let results = try await harness.lifecycle.search("anything", limit: 3)
        #expect(!results.isEmpty)
    }

    @MainActor @Test(arguments: [1, 3])
    func similarPhotosBoundRestartsAfterTheIndexLosesAdmission(interruptions: Int) async throws {
        let payload = Data("model-similar-photos".utf8)
        let (entry, url) = downloadableEntry(id: "model-a", payload: payload)
        let source = uid("a")
        let match = uid("b")
        let runtime = LibraryRuntimeState()
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [source, match],
            runtime: runtime)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        harness.provider.embedder.setEmbeddingIndex(0, for: source)
        harness.provider.embedder.setEmbeddingIndex(0, for: match)
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        try #require(await waitForCompleteIndex(harness, total: 2))

        let photos = [source, match].map { PhotoItem(uid: $0, captureTime: .now, mediaType: "image/jpeg") }
        let library = TimelineSnapshot(orderedItems: photos)
        let controller = MLSmartSearchController(lifecycle: harness.lifecycle)
        let attempts = CommitCounter()
        let checkAdmission: @Sendable (() -> Bool) -> Bool = { check in
            guard attempts.value < interruptions else { return check() }
            attempts.increment()
            runtime.update { $0.memoryPressure = .critical }
            defer { runtime.update { $0.memoryPressure = .normal } }
            let admitted = check()
            #expect(!admitted)
            return admitted
        }
        func lookup() async throws -> [PhotoUID] {
            try await InMemoryMLIndexStore.$checkVectorAdmission.withValue(checkAdmission) {
                try await controller.similarPhotoUIDs(to: source, in: library)
            }
        }
        if interruptions == 1 {
            #expect(try await lookup() == [match])
        } else {
            await #expect(throws: CancellationError.self) { try await lookup() }
        }
        #expect(attempts.value == min(interruptions, 2))
        await harness.lifecycle.shutdown()
    }

    @Test(arguments: [false, true])
    func repeatedSimilarPhotosReuseOnlyTheCurrentLibraryAndIndex(loseAdmission: Bool) async throws {
        let payload = Data("model-similar-photos".utf8)
        let (entry, url) = downloadableEntry(id: "model-a", payload: payload)
        let source = uid("a")
        let match = uid("b")
        let otherMatch = uid("c")
        let runtime = LibraryRuntimeState()
        let coordinator = LibraryResourceCoordinator(runtimeState: runtime) {
            ContinuationGate.onAdmissionClock?()
            return 0
        }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: [source, match, otherMatch],
            runtime: runtime, resourceCoordinator: coordinator)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        harness.provider.embedder.setEmbeddingIndex(0, for: source)
        harness.provider.embedder.setEmbeddingIndex(0, for: match)
        harness.provider.embedder.setEmbeddingIndex(0, for: otherMatch)

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        try #require(await waitForCompleteIndex(harness, total: 3))

        let photos = [source, match, otherMatch].map { PhotoItem(uid: $0, captureTime: .now, mediaType: "image/jpeg") }
        let library = TimelineSnapshot(orderedItems: photos)
        #expect(try await harness.lifecycle.similarPhotoUIDs(to: source, in: library) == [match, otherMatch])
        #expect(try await harness.lifecycle.similarPhotoUIDs(to: source, in: library) == [match, otherMatch])

        let filtered = library.removingItems(withUIDs: [match])
        #expect(try await harness.lifecycle.similarPhotoUIDs(to: source, in: filtered) == [otherMatch])
        #expect(try await harness.lifecycle.similarPhotoUIDs(to: source, in: library) == [match, otherMatch])
        harness.storeProvider.store.remove(uids: [otherMatch], descriptor: entry.descriptor)
        #expect(try await harness.lifecycle.similarPhotoUIDs(to: source, in: library) == [match])

        if loseAdmission {
            let store = harness.storeProvider.store
            let clockCalls = CommitCounter()
            let deniedScans = CommitCounter()
            let changeWhileWaiting: @Sendable () -> Void = {
                clockCalls.increment()
                // The clock is read on enqueue, admission and release. Refuse the admitted cache read,
                // then invalidate the cached index before the replacement permit is granted.
                if clockCalls.value == 2 { runtime.update { $0.memoryPressure = .critical } }
                if clockCalls.value == 3 {
                    store.remove(uids: [match], descriptor: entry.descriptor)
                    runtime.update { $0.memoryPressure = .normal }
                }
            }
            let checkAdmission: @Sendable (() -> Bool) -> Bool = { check in
                guard deniedScans.value == 0 else { return check() }
                deniedScans.increment()
                runtime.update { $0.memoryPressure = .critical }
                defer { runtime.update { $0.memoryPressure = .normal } }
                let admitted = check()
                #expect(!admitted)
                return admitted
            }
            await #expect(throws: CancellationError.self) {
                try await ContinuationGate.$onAdmissionClock.withValue(changeWhileWaiting) {
                    try await InMemoryMLIndexStore.$checkVectorAdmission.withValue(checkAdmission) {
                        try await harness.lifecycle.similarPhotoUIDs(to: source, in: library)
                    }
                }
            }
            #expect(deniedScans.value == 1)
            await harness.lifecycle.shutdown()
            return
        }

        let held = ContinuationGate()
        let permit = Task {
            try await coordinator.withHeavyPermit(.init(workload: .mlInference, intent: .interactive)) { _ in
                await held.wait()
            }
        }
        defer { held.release() }
        await held.waitForEntry()

        let (queued, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let lookup = Task {
            defer { signal.finish() }
            return try await ContinuationGate.$onAdmissionClock.withValue({ _ = signal.yield() }) {
                try await harness.lifecycle.similarPhotoUIDs(to: source, in: library)
            }
        }
        var events = queued.makeAsyncIterator()
        #expect(await events.next() != nil)
        harness.storeProvider.store.remove(uids: [match], descriptor: entry.descriptor)
        held.release()
        try await permit.value
        #expect(try await lookup.value.isEmpty)

        await harness.lifecycle.shutdown()
    }

    @Test func nativeIndexAndScopedSearchShareTheUniversalLifecycle() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let nativeOnly = uid("native-only")
        let assets = [uid("a"), uid("b"), nativeOnly]
        let nativeSearch = RecordingNativeSearch(results: [nativeOnly])
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: assets,
            nativeSearch: nativeSearch
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        // Keep the native hit behind the semantic hits so this exercises rank interleaving,
        // independently of Swift's randomized hashing.
        harness.provider.embedder.setEmbeddingIndex(0, for: assets[0])
        harness.provider.embedder.setEmbeddingIndex(0, for: assets[1])
        harness.provider.embedder.setEmbeddingIndex(1, for: nativeOnly)

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(Set(nativeSearch.indexedUIDs) == Set(assets))
        #expect(await harness.lifecycle.availableSearchScopes() == [.all, .text])
        #expect(try await harness.lifecycle.searchUIDs("receipt", scope: .text, limit: 5) == [nativeOnly])

        let semantic = try await harness.lifecycle.searchUIDs("receipt", scope: .semantic, limit: 5)
        let combined = try await harness.lifecycle.searchUIDs("receipt", scope: .all, limit: 5)
        #expect(!semantic.isEmpty)
        #expect(semantic.first != nativeOnly)
        #expect(combined.first == semantic.first)
        #expect(combined.dropFirst().first == nativeOnly)
        #expect(try await harness.lifecycle.similarPhotoUIDs(to: assets[0], isEligible: { _ in true }) == [assets[1]])

        let semanticHit = try #require(semantic.first)
        harness.assets.set(assets.filter { $0 != semanticHit })
        let restoreInventory: @Sendable () -> Void = { harness.assets.set(assets) }
        let restoredBeforeFusion = try await RecordingNativeSearch.$beforeSearch.withValue(restoreInventory) {
            try await harness.lifecycle.searchUIDs("receipt", scope: .all, limit: 5)
        }
        #expect(!restoredBeforeFusion.contains(semanticHit))

        let removeNativeHit: @Sendable () -> Void = {
            harness.assets.set(Array(assets.prefix(2)))
        }
        let afterRemoval = try await RecordingNativeSearch.$beforeSearch.withValue(removeNativeHit) {
            try await harness.lifecycle.searchUIDs("receipt", scope: .all, limit: 5)
        }
        #expect(afterRemoval == combined.filter { $0 != nativeOnly })

        let replacement = uid("replacement")
        harness.assets.set([replacement])
        await harness.lifecycle.noteLibraryChanged()
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(nativeSearch.indexedUIDs == [replacement])

        await harness.lifecycle.shutdown()
        #expect(nativeSearch.shutdownCount == 1)
    }

    @Test func failedDownloadIsRetryable() async throws {
        let payload = Data("retry-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-retry", payload: payload)
        let assets = [uid("a"), uid("b")]
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: assets,
            failFirst: [urlA: 1]
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        let failed = await waitUntil {
            if case .failed(let failure) = await harness.lifecycle.currentSnapshot().phase {
                return failure.kind == .download && failure.isRetryable
            }
            return false
        }
        #expect(failed)

        await harness.lifecycle.retry()
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(harness.transport.downloadCount == 2)

        let (replacement, urlB) = downloadableEntry(id: "replacement", payload: payload)
        let catalog = MLModelCatalog(entries: [entryA, replacement])
        let runtime = LibraryRuntimeState()
        let next = try makeHarness(
            catalog: catalog, payloads: [urlA: payload, urlB: payload], assets: assets, failFirst: [urlB: 1],
            runtime: runtime)
        defer { try? FileManager.default.removeItem(at: next.layout.rootDirectory) }
        await next.lifecycle.start()
        await next.lifecycle.enable(with: entryA.id)
        await next.lifecycle.select(replacement.id)
        #expect(try next.stateStore.load()?.selectedModelID == entryA.id)
        #expect(await next.lifecycle.currentSnapshot().selectedModelID == entryA.id)
        await next.lifecycle.setIndexingExecutionAllowed(false)
        await next.lifecycle.noteSettingsVisible()
        #expect(next.transport.downloadCount == 2)
        runtime.update { $0.isLowPowerMode = true }
        await next.lifecycle.setIndexingExecutionAllowed(true)
        await next.lifecycle.noteSettingsVisible()
        #expect(next.transport.downloadCount == 2)
        runtime.update {
            $0.isLowPowerMode = false
            $0.network = .init(isReachable: false)
        }
        await next.lifecycle.noteSettingsVisible()
        let offline = MLSmartSearchPresentation(snapshot: await next.lifecycle.currentSnapshot())
        #expect(!offline.canRetry && offline.statusText == L10n.string("library.title_offline"))
        runtime.update { $0.network = .init(isExpensive: true) }
        await next.lifecycle.noteConditionsChanged()
        #expect(try next.stateStore.load()?.activatedDescriptor == replacement.descriptor)
        await next.lifecycle.shutdown()
    }

    @Test func checksumMismatchFailsVerificationAndNeverActivates() async throws {
        let payload = Data("good-bytes".utf8)
        let urlA = URL(string: "https://example.test/model-bad/weights.bin")!
        // Pin a different hash than what the transport serves.
        let wrongSpec = MLModelArtifactSpec(
            relativePath: "Model.mlmodelc/weights.bin", sha256: sha256(Data("other".utf8)),
            byteCount: Int64(payload.count))
        let entryA = MLModelCatalogEntry(
            id: MLModelID("model-bad"),
            displayName: "model-bad",
            family: "Test",
            descriptor: MLModelDescriptor(identifier: "model-bad", version: 1, embeddingDimension: 4),
            tokenizerID: "t",
            preprocessingID: "p",
            license: .mit,
            releaseTrack: .production,
            estimatedInstalledBytes: 1,
            downloadPlan: MLModelDownloadPlan(revision: "rev1", items: [.init(url: urlA, artifact: wrongSpec)])
        )
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: [uid("a")])
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        let failed = await waitUntil {
            if case .failed(let failure) = await harness.lifecycle.currentSnapshot().phase {
                return failure.kind == .verification
            }
            return false
        }
        #expect(failed)
        #expect(harness.provider.builtCount == 0)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entryA.id).path))
    }

    #if DEBUG
        @Test func completedIndexBecomesReadyAfterSelectionPublicationResumes() async throws {
            let payload = Data("model-a-bytes".utf8)
            let (entry, url) = downloadableEntry(id: "model-a", payload: payload)
            let assets = (0..<5).map { uid("asset-\($0)") }
            let harness = try makeHarness(
                catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: assets)
            defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
            let gate = OneShotEmbeddingBarrier()
            await gate.arm()
            await harness.lifecycle.setSelectionCompletionGate { await gate.waitIfArmed() }
            // Smart Search is on without a model, for example after the catalog dropped it; the model is chosen again.
            try harness.stateStore.save(MLSmartSearchPersistentState(isEnabled: true))

            await harness.lifecycle.start()
            let selection = Task { await harness.lifecycle.select(entry.id) }
            await gate.waitUntilBlocked()
            #expect(
                await waitUntil {
                    let snapshot = await harness.lifecycle.currentSnapshot()
                    if case .ready(let progress) = snapshot.indexingState {
                        return progress.totalWorkUnits == assets.count
                            && progress.settledWorkUnits == assets.count
                    }
                    return false
                })
            #expect(await harness.lifecycle.semanticIndexedAssetCount() == assets.count)

            await gate.release()
            await selection.value
            #expect(await waitForCompleteIndex(harness, total: assets.count))
            await harness.lifecycle.shutdown()
        }

        @Test func selectionCompletionPreservesIndexFailureBackoff() async throws {
            let payload = Data("model-a-bytes".utf8)
            let (entry, url) = downloadableEntry(id: "model-a", payload: payload)
            let harness = try makeHarness(
                catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload],
                assets: [uid("asset")], retryDelay: .seconds(30))
            defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
            let session = TrackingSession(descriptor: entry.descriptor, indexFails: true)
            harness.provider.sessionOverride = { _ in session }
            let gate = OneShotEmbeddingBarrier()
            await gate.arm()
            await harness.lifecycle.setSelectionCompletionGate { await gate.waitIfArmed() }
            // Smart Search is on without a model, for example after the catalog dropped it; the model is chosen again.
            try harness.stateStore.save(MLSmartSearchPersistentState(isEnabled: true))

            await harness.lifecycle.start()
            let selection = Task { await harness.lifecycle.select(entry.id) }
            await gate.waitUntilBlocked()
            #expect(
                await waitUntil {
                    if case .failed = await harness.lifecycle.currentSnapshot().indexingState {
                        return true
                    }
                    return false
                })
            #expect(session.indexCount == 1)

            await gate.release()
            await selection.value
            let retriedEarly = await waitUntil(timeout: .milliseconds(250)) {
                session.indexCount > 1
            }
            #expect(!retriedEarly)
            #expect(session.indexCount == 1)
            await harness.lifecycle.shutdown()
        }
    #endif

    @Test func sameSelectionDoesNotReindex() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let assets = (0..<5).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: assets)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        let sessionsBefore = harness.provider.builtCount
        let embedsBefore = harness.provider.embedder.totalCalls

        await harness.lifecycle.select(entryA.id)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(harness.provider.builtCount == sessionsBefore)
        #expect(harness.provider.embedder.totalCalls == embedsBefore)
    }

    @Test func modelSwitchUsesActivatedDescriptorAfterCatalogDrift() async throws {
        let payloadA = Data("model-a-bytes".utf8)
        let payloadB = Data("model-b-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let driftedEntryA = descriptorDriftedEntry(from: entryA, version: 2)
        let catalogProvider = RecordingCatalogProvider(MLModelCatalog(entries: [entryA, entryB]))
        let assets = [uid("asset")]
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: [urlA: payloadA, urlB: payloadB],
            assets: assets,
            catalogProvider: catalogProvider,
            catalogRefreshInterval: .zero
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))

        await catalogProvider.replace(MLModelCatalog(entries: [driftedEntryA, entryB]))
        await harness.lifecycle.noteConditionsChanged()
        #expect(
            await waitUntil {
                let snapshot = await harness.lifecycle.currentSnapshot()
                return snapshot.availableModels.contains { $0.descriptor == driftedEntryA.descriptor }
            })
        #expect(harness.storeProvider.store.count(for: entryA.descriptor) == assets.count)

        harness.transport.blockNextDownload()
        let change = Task { await harness.lifecycle.select(entryB.id) }
        await harness.transport.waitForBlockedDownload()
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        harness.transport.releaseBlockedDownload()
        await change.value
        #expect(try harness.stateStore.load()?.faceRecognitionEnabled == true)
        #expect(await waitForCompleteIndex(harness, total: assets.count))

        #expect(harness.storeProvider.store.count(for: entryA.descriptor) == 0)
        #expect(harness.storeProvider.store.count(for: entryB.descriptor) == assets.count)
    }

    @Test func sameIDAutomaticRevisionUpdateReloadsOnceAndInvalidatesOldVectors() async throws {
        let payloadV1 = Data("model-v1".utf8)
        let payloadV2 = Data("model-v2".utf8)
        let (entryV1, urlV1) = downloadableEntry(id: "model", payload: payloadV1, revision: "rev1")
        let (entryV2, urlV2) = downloadableEntry(id: "model", payload: payloadV2, revision: "rev2")
        let assets = [uid("asset")]
        let catalogProvider = RecordingCatalogProvider(MLModelCatalog(entries: [entryV1]))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryV1]),
            payloads: [urlV1: payloadV1, urlV2: payloadV2],
            assets: assets,
            catalogProvider: catalogProvider,
            catalogRefreshInterval: .zero
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryV1.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(harness.provider.builtCount == 1)
        #expect(harness.storeProvider.store.count(for: entryV1.descriptor) == assets.count)

        await catalogProvider.replace(MLModelCatalog(entries: [entryV2]))
        await harness.lifecycle.noteConditionsChanged()

        #expect(
            await waitUntil {
                harness.provider.builtCount == 2
                    && (try? harness.stateStore.load()?.activatedRevision) == "rev2"
            })
        #expect(try harness.stateStore.load()?.activatedDescriptor == entryV2.descriptor)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(harness.transport.downloadCount == 2)
        #expect(harness.provider.embedder.totalCalls == 2)
        #expect(harness.storeProvider.store.count(for: entryV1.descriptor) == assets.count)

        // A catalog entry without a hosted plan must not reload an already active model.
        let unhostedV2 = MLModelCatalogEntry(
            id: entryV2.id,
            compatibilityKey: entryV2.compatibilityKey,
            displayName: entryV2.displayName,
            family: entryV2.family,
            role: entryV2.role,
            capabilities: entryV2.capabilities,
            sourceRevision: entryV2.sourceRevision,
            descriptor: entryV2.descriptor,
            tokenizerID: entryV2.tokenizerID,
            preprocessingID: entryV2.preprocessingID,
            runtimeContract: entryV2.runtimeContract,
            relevancePolicy: entryV2.relevancePolicy,
            runtimeResourcePaths: entryV2.runtimeResourcePaths,
            license: entryV2.license,
            releaseTrack: entryV2.releaseTrack,
            localizedMetadata: entryV2.localizedMetadata,
            estimatedInstalledBytes: entryV2.estimatedInstalledBytes,
            downloadPlan: nil,
            releaseQualification: nil
        )
        await catalogProvider.replace(MLModelCatalog(entries: [unhostedV2]))
        await harness.lifecycle.noteConditionsChanged()
        await harness.lifecycle.noteConditionsChanged()
        #expect(harness.provider.builtCount == 2)
    }

    @Test func periodicCatalogRefreshAdoptsCompatibleRevisionWithoutHostEvent() async throws {
        let payloadV1 = Data("model-v1".utf8)
        let payloadV2 = Data("model-v2".utf8)
        let (entryV1, urlV1) = downloadableEntry(id: "model", payload: payloadV1, revision: "rev1")
        let (entryV2, urlV2) = downloadableEntry(
            id: "model",
            payload: payloadV2,
            revision: "rev2",
            descriptorVersion: 2
        )
        let catalogProvider = RecordingCatalogProvider(MLModelCatalog(entries: [entryV1]))
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryV1]),
            payloads: [urlV1: payloadV1, urlV2: payloadV2],
            assets: [uid("asset")],
            catalogProvider: catalogProvider,
            catalogRefreshInterval: .milliseconds(10)
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryV1.id)
        #expect(await waitForCompleteIndex(harness, total: 1))

        await catalogProvider.replace(MLModelCatalog(entries: [entryV2]))

        #expect(
            await waitUntil(timeout: .seconds(3)) {
                (try? harness.stateStore.load()?.activatedRevision) == "rev2"
            })
        #expect(await waitForCompleteIndex(harness, total: 1))
        #expect(try harness.stateStore.load()?.activatedDescriptor == entryV2.descriptor)
        await harness.lifecycle.shutdown()
    }

    @Test func coldStartRevisionUpdateRetiresPreviousDescriptorVectors() async throws {
        let payloadV1 = Data("model-v1".utf8)
        let payloadV2 = Data("model-v2".utf8)
        let (entryV1, urlV1) = downloadableEntry(id: "model", payload: payloadV1, revision: "rev1")
        let (entryV2, urlV2) = downloadableEntry(
            id: "model",
            payload: payloadV2,
            revision: "rev2",
            descriptorVersion: 2
        )
        let assets = [uid("asset")]
        let transport = ScriptedTransport(payloads: [urlV1: payloadV1, urlV2: payloadV2])
        let first = try makeHarness(
            catalog: MLModelCatalog(entries: [entryV1]),
            payloads: [urlV1: payloadV1, urlV2: payloadV2],
            assets: assets,
            transportOverride: transport
        )
        defer { try? FileManager.default.removeItem(at: first.layout.rootDirectory) }

        await first.lifecycle.start()
        await first.lifecycle.enable(with: entryV1.id)
        #expect(await waitForCompleteIndex(first, total: assets.count))
        #expect(first.provider.embedder.totalCalls == 1)
        await first.lifecycle.shutdown()

        let second = try makeHarness(
            catalog: MLModelCatalog(entries: [entryV2]),
            payloads: [urlV1: payloadV1, urlV2: payloadV2],
            assets: assets,
            root: first.layout.rootDirectory,
            stateStoreOverride: first.stateStore,
            storeProviderOverride: first.storeProvider,
            transportOverride: transport
        )
        await second.lifecycle.start()

        #expect(await waitForCompleteIndex(second, total: assets.count))
        #expect(second.provider.embedder.totalCalls == 1)
        #expect(try second.stateStore.load()?.activatedRevision == "rev2")
        #expect(try second.stateStore.load()?.activatedDescriptor == entryV2.descriptor)
        #expect(second.storeProvider.store.count(for: entryV1.descriptor) == 0)
        #expect(second.storeProvider.store.count(for: entryV2.descriptor) == assets.count)
    }

    @Test func shutdownJoinsActivationBeforeClosingItsStore() async throws {
        let payload = Data("model-bytes".utf8)
        let (entry, url) = downloadableEntry(id: "model", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]),
            payloads: [url: payload],
            assets: [uid("asset")]
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        harness.provider.blockNextSessionLoad()
        let activation = Task { await harness.lifecycle.enable(with: entry.id) }
        #expect(await waitUntil { harness.provider.sessionLoadStarted })

        let shutdown = Task { await harness.lifecycle.shutdown() }
        #expect(await waitUntil { harness.provider.sessionLoadCancellations == 1 })
        #expect(harness.storeProvider.closeCount == 0)
        harness.provider.releaseBlockedSessionLoad()
        await shutdown.value
        await activation.value

        #expect(harness.storeProvider.closeCount == 1)
        #expect(try harness.stateStore.load()?.activatedRevision == nil)
        await #expect(throws: MLSmartSearchQueryError.unavailable) {
            _ = try await harness.lifecycle.search("anything", limit: 3)
        }
    }

    #if DEBUG
        @Test func developerInstallAfterTurningOffNeitherRevivesNorOrphansTheModel() async throws {
            let entry = MLModelCatalogEntry(
                id: MLModelID("dev-model"),
                displayName: "dev-model",
                family: "Test",
                descriptor: MLModelDescriptor(identifier: "dev-model", version: 1, embeddingDimension: 4),
                tokenizerID: "t",
                preprocessingID: "p",
                license: .mit,
                releaseTrack: .production,
                estimatedInstalledBytes: 1,
                downloadPlan: nil
            )
            let harness = try makeHarness(
                catalog: MLModelCatalog(entries: [entry]),
                payloads: [:],
                assets: [uid("asset")]
            )
            defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
            let artifact = FileManager.default.temporaryDirectory
                .appendingPathComponent("ml-dev-artifact-\(UUID().uuidString)", isDirectory: true)
            let model = artifact.appendingPathComponent("Test.mlmodelc", isDirectory: true)
            try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: model.appendingPathComponent("model.bin"))
            defer { try? FileManager.default.removeItem(at: artifact) }

            await harness.lifecycle.start()
            await harness.lifecycle.enable(with: entry.id)
            let gate = ContinuationGate()
            await harness.lifecycle.setDeveloperInstallContinuationGate { await gate.wait() }

            let install = Task { await harness.lifecycle.installDeveloperModel(from: artifact, for: entry.id) }
            #expect(await waitUntil { gate.hasEntered })
            #expect(FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entry.id).path))

            await harness.lifecycle.disableAndPurge()
            #expect(!(await harness.lifecycle.currentSnapshot().isEnabled))
            gate.release()
            await install.value

            let snapshot = await harness.lifecycle.currentSnapshot()
            #expect(!snapshot.isEnabled)
            #expect(snapshot.selectedModelID == nil)
            #expect(!FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entry.id).path))
        }
    #endif

    private final class ContinuationGate: @unchecked Sendable {
        @TaskLocal static var onAdmissionClock: (@Sendable () -> Void)?
        private let lock = NSLock()
        private let entry = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private var entered = false
        func waitForEntry() async { for await _ in entry.stream { break } }

        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?

        var hasEntered: Bool { lock.withLock { entered } }

        /// Only the first caller blocks. Later callers pass through, so a regression that starts a
        /// second operation fails its assertions instead of hanging the test run.
        func wait() async {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if released || entered { return true }
                    entered = true
                    entry.continuation.yield()
                    self.continuation = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        func release() {
            let waiting = lock.withLock {
                released = true
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume()
        }
    }

    private final class CommitCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test func activationCannotCommitAfterNewerSelection() async throws {
        let payloadA = Data("model-a-bytes".utf8)
        let payloadB = Data("model-b-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: [urlA: payloadA, urlB: payloadB],
            assets: [uid("asset")]
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        harness.provider.blockNextSessionLoad()
        let activationA = Task { await harness.lifecycle.enable(with: entryA.id) }
        #expect(await waitUntil { harness.provider.sessionLoadStarted })

        let activationB = Task { await harness.lifecycle.select(entryB.id) }
        #expect(
            await waitUntil {
                await harness.lifecycle.currentSnapshot().selectedModelID == entryB.id
            })
        #expect(await waitUntil { harness.provider.sessionLoadCancellations == 1 })
        #expect(FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entryA.id).path))
        harness.provider.releaseBlockedSessionLoad()
        await activationA.value
        await activationB.value

        #expect(await waitForCompleteIndex(harness, total: 1))
        #expect(await harness.lifecycle.currentSnapshot().selectedModelID == entryB.id)
        #expect(harness.provider.builtCount == 2)
        #expect(try harness.stateStore.load()?.selectedModelID == entryB.id)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entryA.id).path))
    }

    @Test func modelSwitchRetiresOldEpochCompletely() async throws {
        let payloadA = Data("model-a-bytes".utf8)
        let payloadB = Data("model-b-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let assets = (0..<10).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: [urlA: payloadA, urlB: payloadB],
            assets: assets
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(harness.storeProvider.store.count(for: entryA.descriptor) == assets.count)

        await harness.lifecycle.select(entryB.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))

        // The previous epoch has no rows or artifacts, and the selected epoch is complete.
        #expect(harness.storeProvider.store.count(for: entryA.descriptor) == 0)
        #expect(harness.storeProvider.store.count(for: entryB.descriptor) == assets.count)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entryA.id).path))
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.selectedModelID == entryB.id)

        let results = try await harness.lifecycle.search("anything", limit: 5)
        #expect(results.descriptor == entryB.descriptor)
    }

    @Test func cancelledNativeSuppressionReadCannotPublishRetiredStorageFailure() async throws {
        let asset = uid("native-suppressed")
        let suppressionRead = BlockingSuppressionRead(result: [asset])
        let native = RecordingNativeSearch(
            results: [],
            permanentlyUnavailable: [asset],
            suppressionRead: suppressionRead
        )
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [localModelEntry()]),
            payloads: [:],
            assets: [asset],
            nativeSearch: native
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        let stream = await harness.lifecycle.snapshots()
        let observations = Task {
            var snapshots: [MLSmartSearchSnapshot] = []
            for await snapshot in stream { snapshots.append(snapshot) }
            return snapshots
        }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: localModelEntry().id)
        await suppressionRead.waitUntilStarted()

        let stopping = Task { await harness.lifecycle.setIndexingExecutionAllowed(false) }
        await suppressionRead.waitUntilCancelled()
        await stopping.value

        if case .failed(let failure) = await harness.lifecycle.currentSnapshot().indexingState {
            #expect(failure.debugDescription != "native analysis suppression state unavailable")
        }
        await harness.lifecycle.shutdown()
        let snapshots = await observations.value
        #expect(
            !snapshots.contains { snapshot in
                guard case .failed(let failure) = snapshot.indexingState else { return false }
                return failure.debugDescription == "native analysis suppression state unavailable"
            }, "Even a briefly published retired storage failure violates the session boundary")
    }

    @Test func permanentFailuresStayCountedAcrossQuantaWithOneLibraryRead() async throws {
        let payload = Data("semantic-suppression-model".utf8)
        let (entry, url) = downloadableEntry(id: "persisted-failure", payload: payload)
        let storedFailure = uid("stored-failure")
        let newFailure = uid("new-failure")
        let nativeFailure = uid("native-failure")
        let assets = [storedFailure, newFailure, nativeFailure] + (0..<4).map { uid("fresh\($0)") }
        let native = RecordingNativeSearch(results: [], permanentlyUnavailable: [nativeFailure, storedFailure])
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]), payloads: [url: payload], assets: assets, nativeSearch: native
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let store = harness.storeProvider.store
        #expect(
            store.recordFailures([
                MLIndexFailureRecord(
                    uid: storedFailure, descriptor: entry.descriptor, kind: .permanent,
                    reason: "unsupported", attempts: 1)
            ]))
        harness.provider.embedder.fail([newFailure], with: .permanentFailure(reason: "unsupported"))
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(
            await waitUntil {
                guard case .ready(let progress) = await harness.lifecycle.currentSnapshot().indexingState else {
                    return false
                }
                return progress.permanentlyUnavailableAssets == 3
            })
        #expect(store.failureReadCount == 2, "one read plans the library and one read seeds the failed photos")
        await harness.lifecycle.shutdown()
    }

    @Test func aNativeStorageFailureLeavesTheSemanticTurnAvailable() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "semantic", payload: payload)
        let assets = [uid("a"), uid("b")]
        let native = RecordingNativeSearch(results: [], storageFailure: true)
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [url: payload], assets: assets, nativeSearch: native)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        harness.governor.set(false)
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        harness.governor.set(true)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(native.indexCount > 0)
        #expect(harness.provider.embedder.totalCalls == assets.count)
        #expect(!MLSmartSearchPresentation(snapshot: snapshot).canRetry)
        guard case .failed = snapshot.indexingState else {
            Issue.record("The failing native index must stay visible")
            await harness.lifecycle.shutdown()
            return
        }
        await harness.lifecycle.shutdown()
    }

    @Test func missingThumbnailsWaitForTheNextWakeWhileNativeWorkContinues() async throws {
        let payload = Data("model".utf8)
        let (entry, url) = downloadableEntry(id: "missing-thumbnails", payload: payload)
        let assets = (0..<4).map { uid("missing\($0)") }
        let native = RecordingNativeSearch(results: [], unfinishedQuanta: 6)
        let harness = try makeHarness(
            catalog: .init(entries: [entry]), payloads: [url: payload], assets: assets,
            closedGateRecheckDelay: .seconds(60), nativeSearch: native)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let embedder = harness.provider.embedder
        embedder.fail(assets, with: .transientFailure)
        harness.governor.set(false)
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(
            await waitUntil {
                if case .waiting = await harness.lifecycle.currentSnapshot().phase { return true }
                return false
            })

        harness.governor.set(true)
        for round in 1...2 {
            await harness.lifecycle.noteConditionsChanged()
            #expect(
                await waitUntil {
                    guard case .waiting = await harness.lifecycle.currentSnapshot().indexingState else { return false }
                    return native.indexCount > 6 && embedder.totalCalls >= round * assets.count
                })
            #expect(embedder.totalCalls == round * assets.count, "each wake tries every missing thumbnail once")
        }
        await harness.lifecycle.shutdown()
    }

    @Test func replacedSemanticSessionCannotPublishRetiredSuppressionFailure() async throws {
        let asset = uid("semantic-suppressed")
        let suppressionRead = BlockingSuppressionRead(result: [asset])
        let payload = Data("semantic-suppression-model".utf8)
        let (entryA, urlA) = downloadableEntry(id: "suppression-a", payload: payload)
        let (entryB, urlB) = downloadableEntry(id: "suppression-b", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: [urlA: payload, urlB: payload],
            assets: [asset]
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        harness.provider.sessionOverride = { model in
            if model.entry.id == entryA.id {
                return FixedSemanticSession(
                    descriptor: model.entry.descriptor,
                    permanentlyUnavailable: [asset],
                    suppressionRead: suppressionRead
                )
            }
            return FixedSemanticSession(descriptor: model.entry.descriptor)
        }

        let stream = await harness.lifecycle.snapshots()
        let observations = Task {
            var snapshots: [MLSmartSearchSnapshot] = []
            for await snapshot in stream { snapshots.append(snapshot) }
            return snapshots
        }
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        await suppressionRead.waitUntilStarted()

        let switching = Task { await harness.lifecycle.select(entryB.id) }
        await suppressionRead.waitUntilCancelled()
        await switching.value

        #expect(await harness.lifecycle.currentSnapshot().selectedModelID == entryB.id)
        if case .failed(let failure) = await harness.lifecycle.currentSnapshot().indexingState {
            #expect(failure.debugDescription != "semantic suppression state unavailable")
        }
        await harness.lifecycle.shutdown()
        let snapshots = await observations.value
        #expect(
            !snapshots.contains { snapshot in
                guard case .failed(let failure) = snapshot.indexingState else { return false }
                return failure.debugDescription == "semantic suppression state unavailable"
            }, "Even a briefly published retired storage failure violates the session boundary")
    }

    @Test func staleQueryFromPreviousEpochIsDiscarded() async throws {
        /// Session whose search blocks until released.
        final class BlockingSession: WholePassSession, @unchecked Sendable {
            let descriptor: MLModelDescriptor
            private let lock = NSLock()
            private var releaseSearch: CheckedContinuation<Void, Never>?
            private var released = false

            init(descriptor: MLModelDescriptor) { self.descriptor = descriptor }

            func index(_ assets: [PhotoUID], observer: MLIndexPassObserver) async -> MLIndexPassOutcome {
                MLIndexPassOutcome(
                    report: MLIndexBatchReport(total: assets.count, skippedAlreadyIndexed: assets.count),
                    ranToCompletion: true,
                    newPermanentFailures: [],
                    progress: MLIndexProgress(
                        phase: .completed,
                        descriptor: descriptor,
                        totalAssets: assets.count,
                        alreadyIndexed: assets.count
                    )
                )
            }

            func search(_ text: String, limit: Int) async throws -> MLSearchResults {
                await withCheckedContinuation { continuation in
                    let alreadyReleased = lock.withLock {
                        if released { return true }
                        releaseSearch = continuation
                        return false
                    }
                    if alreadyReleased { continuation.resume() }
                }
                return MLSearchResults(
                    descriptor: descriptor, queryText: text,
                    results: [
                        MLSearchResult(uid: PhotoUID(volumeID: "vol1", nodeID: "old-epoch"), score: 1)
                    ])
            }

            func release() {
                let continuation = lock.withLock {
                    released = true
                    let c = releaseSearch
                    releaseSearch = nil
                    return c
                }
                continuation?.resume()
            }

            func releaseMemory() async {}
            func shutdown() async {}
        }

        let payloadA = Data("model-a-bytes".utf8)
        let payloadB = Data("model-b-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let assets = [uid("asset-0")]
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: [urlA: payloadA, urlB: payloadB],
            assets: assets
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        let blockingSession = BlockingSession(descriptor: entryA.descriptor)
        harness.provider.sessionOverride = { model in
            model.entry.id == entryA.id
                ? blockingSession
                : BlockingSession(descriptor: model.entry.descriptor)
        }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        _ = await waitUntil {
            if case .ready = await harness.lifecycle.currentSnapshot().phase { return true }
            return false
        }

        // The query is in flight.
        let pending = Task { try await harness.lifecycle.search("old query", limit: 5) }
        try? await Task.sleep(for: .milliseconds(100))
        // The model switches while the query is in flight.
        let switching = Task { await harness.lifecycle.select(entryB.id) }
        #expect(
            await waitUntil {
                let snapshot = await harness.lifecycle.currentSnapshot()
                return snapshot.selectedModelID == entryB.id && !snapshot.isSearchAvailable
            })
        // The query completes after the switch and must be discarded.
        blockingSession.release()
        await #expect(throws: MLSmartSearchQueryError.staleEpoch) {
            _ = try await pending.value
        }
        await switching.value
    }

    @Test func newAndDeletedAssetsReconcileDuringIndexing() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let initial = (0..<4).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: initial)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: initial.count))

        // New asset arrives, one asset is deleted.
        let added = uid("asset-new")
        var next = initial
        next.removeFirst()
        next.append(added)
        harness.assets.set(next)
        await harness.lifecycle.noteLibraryChanged()

        #expect(
            await waitUntil {
                harness.storeProvider.store.contains(uid: added, descriptor: entryA.descriptor)
                    && !harness.storeProvider.store.contains(uid: initial[0], descriptor: entryA.descriptor)
            })
        // No duplicate work: unchanged assets embedded exactly once.
        #expect(harness.provider.embedder.callCount(initial[1]) == 1)
    }

    @Test func hydratingInventoryNeverAuthorizesSemanticDeletion() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entry, url) = downloadableEntry(id: "model-a", payload: payload)
        let initial = (0..<4).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]),
            payloads: [url: payload],
            assets: initial,
            retryDelay: .milliseconds(20)
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(await waitForCompleteIndex(harness, total: initial.count))

        harness.assets.beginHydration()
        await harness.lifecycle.noteLibraryChanged()
        #expect(
            await waitUntil {
                if case .waiting = await harness.lifecycle.currentSnapshot().indexingState {
                    return true
                }
                return false
            })
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == initial.count)

        let retained = Array(initial.dropFirst())
        harness.assets.set(retained)
        await harness.lifecycle.noteLibraryChanged()
        #expect(
            await waitUntil {
                !harness.storeProvider.store.contains(uid: initial[0], descriptor: entry.descriptor)
            })
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == retained.count)
    }

    @Test func authoritativeInventoryRemovesVectorsAddedDuringHydration() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entry, url) = downloadableEntry(id: "model-a", payload: payload)
        let retained = uid("retained")
        let transient = uid("transient")
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entry]),
            payloads: [url: payload],
            assets: [retained],
            retryDelay: .milliseconds(20)
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entry.id)
        #expect(await waitForCompleteIndex(harness, total: 1))

        harness.assets.setHydrating([retained, transient])
        await harness.lifecycle.noteLibraryChanged()
        #expect(
            await waitUntil {
                harness.storeProvider.store.contains(
                    uid: transient,
                    descriptor: entry.descriptor
                )
            }
        )

        harness.assets.set([retained])
        await harness.lifecycle.noteLibraryChanged()
        #expect(
            await waitUntil {
                !harness.storeProvider.store.contains(
                    uid: transient,
                    descriptor: entry.descriptor
                )
            }
        )
        #expect(harness.storeProvider.store.count(for: entry.descriptor) == 1)
    }

    @Test func closedGovernorRechecksAndResumesWithoutAHostKick() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let assets = (0..<6).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: assets,
            retryDelay: .seconds(60),
            closedGateRecheckDelay: .milliseconds(50)
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        harness.governor.set(false)
        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        _ = await waitUntil {
            if case .waiting = await harness.lifecycle.currentSnapshot().phase { return true }
            return false
        }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(harness.provider.embedder.totalCalls == 0)

        harness.governor.set(true)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
    }

    @Test func disablePurgesEverythingAndIsIdempotent() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let assets = (0..<6).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: assets)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        // Sibling file outside the Smart Search root must survive the purge.
        let sibling = harness.layout.rootDirectory.deletingLastPathComponent()
            .appendingPathComponent("unrelated-\(UUID().uuidString).txt")
        try Data("keep me".utf8).write(to: sibling)
        defer { try? FileManager.default.removeItem(at: sibling) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(FileManager.default.fileExists(atPath: harness.layout.rootDirectory.path))

        await harness.lifecycle.disableAndPurge()
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.phase == .disabled)
        #expect(!snapshot.isEnabled)
        #expect(!snapshot.isSearchAvailable)
        // The entire Smart Search root is gone: index DB + WAL/SHM, models, tmp, state file.
        #expect(!FileManager.default.fileExists(atPath: harness.layout.rootDirectory.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path))
        #expect(try harness.stateStore.load() == nil)

        // Second disable is harmless.
        await harness.lifecycle.disableAndPurge()
        #expect(await harness.lifecycle.currentSnapshot().phase == .disabled)
    }

    @Test func purgeInventoryRemovesRealDatabaseAndSidecars() async throws {
        struct IdentityCipher: MLVectorCipher {
            func seal(_ plaintext: Data, context: MLVectorCipherContext) throws -> Data { plaintext }
            func open(_ ciphertext: Data, context: MLVectorCipherContext) throws -> Data { ciphertext }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-purge-inventory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)

        // Create the full artifact inventory: SQLite DB (+WAL via a write), a model install,
        // a partial download, and the state file.
        let storeProvider = SQLiteMLIndexStoreProvider(url: layout.indexDatabaseURL, cipher: IdentityCipher())
        let store = try #require(storeProvider.openStore())
        let descriptor = MLModelDescriptor(identifier: "model-a", version: 1, embeddingDimension: 4)
        store.upsert([MLEmbeddingRecord(uid: uid("a"), descriptor: descriptor, vector: [1, 0, 0, 0])])

        try FileManager.default.createDirectory(
            at: layout.installDirectory(for: MLModelID("model-a"), revision: "rev1"), withIntermediateDirectories: true)
        let installedModel = layout.installDirectory(for: MLModelID("model-a"), revision: "rev1")
            .appendingPathComponent("Model.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: installedModel, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: installedModel.appendingPathComponent("weights.bin"))
        try FileManager.default.createDirectory(at: layout.temporaryDirectory, withIntermediateDirectories: true)
        let partial = layout.stagingDirectory(for: MLModelID("model-a"), revision: "rev2")
            .appendingPathComponent("Model.mlmodelc/weights.bin.partial")
        try FileManager.default.createDirectory(
            at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: partial)
        let stateStore = FileMLSmartSearchStateStore(layout: layout)
        try stateStore.save(
            MLSmartSearchPersistentState(
                isEnabled: true,
                selectedModelID: MLModelID("model-a")
            ))

        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: [uid("a")],
            root: root
        )

        // Use the SQLite-backed provider for this test so purge must close real handles.
        let lifecycle = MLSmartSearchLifecycle(
            dependencies: .init(
                catalog: MLModelCatalog(entries: [entryA]),
                layout: layout,
                stateStore: stateStore,
                installer: MLModelInstaller(layout: layout, transport: harness.transport),
                storeProvider: storeProvider,
                runtimeProvider: harness.provider,
                assetsProvider: { .authoritative([PhotoUID(volumeID: "vol1", nodeID: "a")]) },
                governor: MLAlwaysPermitsIndexing(),
                allowsDeveloperModels: true
            )
        )
        await lifecycle.start()
        await lifecycle.disableAndPurge()

        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func crashDuringPurgeCompletesOnNextStart() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-crash-purge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)

        // Simulate a crash mid-purge: journal written, files still present.
        let stateStore = FileMLSmartSearchStateStore(layout: layout)
        try stateStore.save(
            MLSmartSearchPersistentState(
                isEnabled: false,
                selectedModelID: entryA.id,
                pendingOperation: .purge
            ))
        try FileManager.default.createDirectory(at: layout.modelsDirectory, withIntermediateDirectories: true)
        try Data("leftover".utf8).write(to: layout.modelsDirectory.appendingPathComponent("leftover.bin"))

        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: [uid("a")], root: root)
        await harness.lifecycle.start()

        #expect(await harness.lifecycle.currentSnapshot().phase == .disabled)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func aPurgeThatStopsHalfwayIsFinishedAtTheNextStart() async throws {
        let harness = try makeHarness(catalog: .init(entries: []), payloads: [:], assets: [])
        let root = harness.layout.rootDirectory
        let blocked = root.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("faces".utf8).write(to: blocked.appendingPathComponent("faces"))
        func setWritable(_ writable: Bool) throws {
            try FileManager.default.setAttributes(
                [.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: blocked.path)
        }
        defer {
            try? setWritable(true)
            try? FileManager.default.removeItem(at: root)
        }
        await harness.lifecycle.start()
        try setWritable(false)
        await harness.lifecycle.disableAndPurge()
        #expect(try harness.stateStore.load()?.pendingOperation == .purge)

        #expect(!MLSmartSearchPresentation(snapshot: await harness.lifecycle.currentSnapshot()).canRetry)
        try setWritable(true)
        let full = FlakyStateStore(layout: harness.layout)
        full.setFailing(true, error: CocoaError(.fileWriteOutOfSpace))
        let next = try makeHarness(
            catalog: .init(entries: []), payloads: [:], assets: [], root: root, stateStoreOverride: full)
        let fresh = try makeHarness(
            catalog: .init(entries: []), payloads: [:], assets: [], root: root, stateStoreOverride: full)
        await harness.lifecycle.shutdown()
        let files = FileManager.default
        let target = root.appendingPathExtension("target")
        defer { try? files.removeItem(at: target) }
        try files.moveItem(at: root, to: target)
        try files.createSymbolicLink(at: root, withDestinationURL: target)
        let writes = CommitCounter()
        full.setFailing(false)
        full.setFailing { _ in
            writes.increment()
            return true
        }
        await fresh.lifecycle.disableAndPurge()
        #expect(writes.value == 0)
        await fresh.lifecycle.shutdown()
        full.setFailing(where: nil)
        full.setFailing(true, error: CocoaError(.fileWriteOutOfSpace))
        await next.lifecycle.start()
        let targetFace = target.appendingPathComponent("blocked/faces")
        try #require(files.fileExists(atPath: targetFace.path))
        #expect(try next.stateStore.load()?.pendingOperation == .purge)
        let refused = await next.lifecycle.currentSnapshot()
        #expect(refused.removal == .pending && !MLSmartSearchPresentation(snapshot: refused).canRetry)
        await next.lifecycle.retry()
        #expect(await next.lifecycle.currentSnapshot() == refused)

        try files.removeItem(at: root)
        try files.moveItem(at: target, to: root)
        await next.lifecycle.noteSettingsVisible()
        #expect(await next.lifecycle.currentSnapshot().phase == .disabled)
        #expect(!files.fileExists(atPath: root.path))
    }

    @Test(arguments: [true, false]) func crashBetweenInstallAndActivationRecoversWithoutRedownload(
        interrupted: Bool
    ) async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(
            id: "model-a",
            payload: payload,
            includeQualification: false
        )
        let assets = (0..<3).map { uid("asset-\($0)") }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-crash-activate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)

        // First session: install completes (transport used once), then "crash" before the
        // state store records the activation.
        let installTransport = ScriptedTransport(payloads: [urlA: payload])
        let installer = MLModelInstaller(layout: layout, transport: installTransport)
        _ = try await installer.install(entryA) { _ in }
        #expect(installTransport.downloadCount == 1)
        try FileMLSmartSearchStateStore(layout: layout).save(
            MLSmartSearchPersistentState(
                isEnabled: true,
                selectedModelID: entryA.id,
                activatedRevision: nil
            )
        )

        // An interrupted session load leaves a verified installation and a fresh catalog.
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: assets, root: root)
        if interrupted { harness.provider.failNext() }
        await harness.lifecycle.start()
        if interrupted {
            #expect(try harness.stateStore.load()?.activatedRevision == nil)
            await harness.lifecycle.noteSettingsVisible()
        }
        try #require(try harness.stateStore.load()?.activatedRevision != nil)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(harness.transport.downloadCount == 0)
    }

    @Test(arguments: [false, true]) func crashMidSwitchRetiresOldEpochOnNextStart(offline: Bool) async throws {
        let payloadA = Data("model-a-bytes".utf8)
        let payloadB = Data("model-b-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let driftedEntryA = descriptorDriftedEntry(from: entryA, version: 2)
        let assets = (0..<3).map { uid("asset-\($0)") }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-crash-switch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)

        // Both models installed; switch journaled but interrupted before cleanup.
        let transport = ScriptedTransport(payloads: [urlA: payloadA, urlB: payloadB])
        let installer = MLModelInstaller(layout: layout, transport: transport)
        _ = try await installer.install(entryA) { _ in }
        _ = try await installer.install(entryB) { _ in }
        try FileMLSmartSearchStateStore(layout: layout).save(
            MLSmartSearchPersistentState(
                isEnabled: true,
                selectedModelID: entryB.id,
                activatedRevision: nil,
                activatedDescriptor: entryA.descriptor,
                pendingOperation: .switchModel(from: entryA.id, to: entryB.id), faceRecognitionEnabled: true
            ))

        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [driftedEntryA, entryB]),
            payloads: [urlA: payloadA, urlB: payloadB],
            assets: assets,
            root: root,
            catalogProvider: offline ? FailingOnceCatalogProvider(.init(entries: [driftedEntryA, entryB])) : nil
        )
        // Seed old-epoch rows that the recovery must remove.
        harness.storeProvider.store.upsert([
            MLEmbeddingRecord(uid: assets[0], descriptor: entryA.descriptor, vector: [1, 0, 0, 0])
        ])

        await harness.lifecycle.start()
        if offline {
            await harness.lifecycle.noteConditionsChanged()
            try #require(try harness.stateStore.load()?.pendingOperation == nil)
        }
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(try harness.stateStore.load()?.faceRecognitionEnabled == true)
        #expect(harness.storeProvider.store.count(for: entryA.descriptor) == 0)
        #expect(harness.storeProvider.store.count(for: entryB.descriptor) == assets.count)
        #expect(
            await waitUntil {
                !FileManager.default.fileExists(atPath: layout.modelDirectory(for: entryA.id).path)
            })
        #expect(harness.transport.downloadCount == 0)
    }

    @Test func developerModelsAreInvisibleAndUnselectableWithoutTheCapability() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let (entryDev, _) = downloadableEntry(id: "model-dev", payload: payload, track: .developerOnly)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA, entryDev]),
            payloads: [urlA: payload],
            assets: [uid("a")],
            allowsDeveloperModels: false
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        _ = await waitForCompleteIndex(harness, total: 1)

        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.availableModels.map(\.id) == [entryA.id])

        await harness.lifecycle.select(entryDev.id)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await harness.lifecycle.currentSnapshot().selectedModelID == entryA.id)
    }

    private func makeFlakyHarness(
        catalog: MLModelCatalog,
        payloads: [URL: Data],
        assets: [PhotoUID]
    ) throws -> (Harness, FlakyStateStore) {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-lifecycle-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let flaky = FlakyStateStore(layout: MLModelInstallLayout(rootDirectory: rootDir))
        let harness = try makeHarness(
            catalog: catalog,
            payloads: payloads,
            assets: assets,
            root: rootDir,
            stateStoreOverride: flaky
        )
        return (harness, flaky)
    }

    private func waitForStorageFailure(_ harness: Harness) async -> Bool {
        await waitUntil {
            if case .failed(let failure) = await harness.lifecycle.currentSnapshot().phase {
                return failure.kind == .storage && failure.isRetryable
            }
            return false
        }
    }

    @Test("Search stays off until the next switch-on if the first save fails")
    @MainActor func failedEnableJournalWriteIsHonestAndRetryable() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let assets = (0..<3).map { uid("asset-\($0)") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let flaky = FlakyStateStore(layout: .init(rootDirectory: root))
        let native = RecordingNativeSearch(results: assets)
        let attempts = CommitCounter()
        let harness = try makeHarness(
            catalog: .init(entries: [entryA]), payloads: [urlA: payload], assets: assets,
            root: root, stateStoreOverride: flaky,
            nativeSearchFactoryOverride: {
                attempts.increment()
                return native
            },
            makeFaceAnalyzer: { OneFaceAnalyzer(version: .init(detectorRevision: "r", model: $0.entry.descriptor)) })
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.noteSettingsVisible()
        let controller = MLSmartSearchController(lifecycle: harness.lifecycle)
        func turnOn() async {
            let intent = controller.snapshot.startIntent + 1
            controller.enableRecommended(preferredLanguages: ["en"])
            while controller.snapshot.startIntent < intent || controller.snapshot.isStartPending {
                await withCheckedContinuation { done in
                    withObservationTracking {
                        _ = controller.snapshot
                    } onChange: {
                        done.resume()
                    }
                }
            }
        }

        let storage = L10n.string("mlsearch.status_failed_storage")
        let failures: [(any Error, String)] = [
            (POSIXError(.EINTR), storage), (CocoaError(.fileWriteNoPermission), storage),
            (CocoaError(.fileWriteOutOfSpace), L10n.string("mlsearch.status_failed_space")),
        ]
        for (error, message) in failures {
            flaky.setFailing(true, error: error)
            await turnOn()
            let snapshot = controller.snapshot
            #expect(!snapshot.needsRemovalConfirmation && !controller.startSwitch.isStarting(snapshot))
            #expect(!controller.presentation.canRetry)
            #expect(controller.presentation.statusText == message)
        }
        // Freeing space while the switch reads Off must not restart the discarded request.
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        #expect(!(await harness.lifecycle.currentSnapshot()).faceRecognitionEnabled)
        flaky.setFailing(false)
        await harness.lifecycle.noteConditionsChanged()
        await harness.lifecycle.noteSettingsVisible()
        await harness.lifecycle.setIndexingExecutionAllowed(true)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.faceDatabaseURL.path))
        #expect(attempts.value == 0 && native.indexCount == 0)
        #expect(harness.transport.downloadCount == 0)
        #expect(try flaky.load() == nil)
        try #require(!(await harness.lifecycle.currentSnapshot()).isEnabled)

        // A failed off is a veto even when the master switch is still off.
        await harness.lifecycle.setFaceRecognition(true, intent: 2)
        flaky.setFailing(true)
        await harness.lifecycle.setFaceRecognition(false, intent: 3)
        #expect(try flaky.load()?.faceRecognitionEnabled == true)
        flaky.setFailing(false)
        await turnOn()
        await harness.lifecycle.awaitRecommendedStart()
        #expect(try flaky.load()?.isEnabled == true)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .complete)
        #expect(await harness.lifecycle.currentSnapshot().peopleSession == nil)
        #expect(harness.provider.embedder.totalCalls == assets.count)
        #expect(Set(native.indexedUIDs) == Set(assets))
        #expect(!FileManager.default.fileExists(atPath: harness.layout.faceDatabaseURL.path))
        #expect(try flaky.load()?.selectedModelID == entryA.id)
        await harness.lifecycle.setFaceRecognition(false, intent: 4)
        await harness.lifecycle.setFaceRecognition(true, intent: 5)
        #expect(await harness.lifecycle.currentSnapshot().peopleSession != nil)
        flaky.setFailing(true)
        await harness.lifecycle.setFaceRecognition(false, intent: 6)
        let failed = await harness.lifecycle.currentSnapshot()
        #expect(failed.peopleSession == nil && failed.faceSaveFailed)
        #expect(!MLSmartSearchPresentation(snapshot: failed).canRetry)
        #expect(try flaky.load()?.faceRecognitionEnabled == true)
        flaky.setFailing(false)
        await harness.lifecycle.setFaceRecognition(false, intent: 7)
        let saved = await harness.lifecycle.currentSnapshot()
        #expect(saved.failure == nil && !saved.faceSaveFailed)
        #expect(try flaky.load()?.faceRecognitionEnabled == false)
        let builds = harness.provider.builtCount
        flaky.setFailing(true)
        await harness.lifecycle.setFaceRecognition(true, intent: 8)
        flaky.setFailing(false)
        await harness.lifecycle.retry()
        #expect(harness.provider.builtCount == builds)
        #expect(await harness.lifecycle.currentSnapshot().peopleSession == nil)
        await harness.lifecycle.shutdown()
    }

    @Test func failedActivationStateWriteClosesSessionAndNeverStartsIndexing() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let (harness, flaky) = try makeFlakyHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: [uid("asset-a")]
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }
        let recorder = SessionRecorder()
        harness.provider.sessionOverride = { recorder.make($0) }

        await harness.lifecycle.start()
        flaky.setFailingActivationWrites(true)
        await harness.lifecycle.enable(with: entryA.id)

        #expect(await waitForStorageFailure(harness))
        #expect(harness.provider.builtCount == 1)
        #expect(recorder.sessions.count == 1)
        #expect(recorder.sessions[0].shutdownCount == 1)
        #expect(recorder.sessions[0].indexCount == 0)
        #expect(try flaky.load()?.activatedRevision == nil)
        #expect(try flaky.load()?.activatedDescriptor == nil)
        await #expect(throws: MLSmartSearchQueryError.unavailable) {
            _ = try await harness.lifecycle.search("anything", limit: 3)
        }

        flaky.setFailingActivationWrites(false)
        await harness.lifecycle.retry()
        #expect(
            await waitUntil {
                recorder.sessions.count == 2 && recorder.sessions[1].indexCount > 0
            })
        #expect(harness.provider.builtCount == 2)
        #expect(recorder.sessions[0].shutdownCount == 1)
        await harness.lifecycle.shutdown()
    }

    @Test func knownPermanentRuntimeFailureBlocksRepeatedAttemptsInOneSession() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: [uid("asset-a")]
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        harness.provider.failNextRuntime(
            with: MLRuntimeFailure(
                category: .invalidOutputSchema,
                debugDescription: "embedding"
            ))
        await harness.lifecycle.enable(with: entryA.id)

        let failed = await waitUntil {
            if case .failed(let failure) = await harness.lifecycle.currentSnapshot().phase {
                return failure.kind == .modelLoad && !failure.isRetryable
            }
            return false
        }
        #expect(failed)
        #expect(harness.provider.attemptCount == 1)

        // Retry and condition wakes are both no-ops for the known permanent epoch. The runtime
        // must not enter an automatic or infinite model-load loop.
        await harness.lifecycle.retry()
        await harness.lifecycle.noteConditionsChanged()
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.provider.attemptCount == 1)
    }

    @Test func relaunchMayRetryAPreviouslyBlockedRuntimeEpoch() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-runtime-relaunch-\(UUID().uuidString)", isDirectory: true)
        let first = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: [uid("asset-a")],
            root: root
        )
        defer { try? FileManager.default.removeItem(at: root) }

        await first.lifecycle.start()
        first.provider.failNextRuntime(
            with: MLRuntimeFailure(
                category: .missingModel,
                debugDescription: "model artifact unavailable"
            ))
        await first.lifecycle.enable(with: entryA.id)
        #expect(
            await waitUntil {
                if case .failed(let failure) = await first.lifecycle.currentSnapshot().phase {
                    return !failure.isRetryable
                }
                return false
            })
        await first.lifecycle.shutdown()

        let relaunched = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: [uid("asset-a")],
            root: root
        )
        await relaunched.lifecycle.start()
        #expect(await waitForCompleteIndex(relaunched, total: 1))
        #expect(relaunched.provider.attemptCount == 1)
    }

    @Test(arguments: [0, 1, 2]) func corruptStateIsReportedAndCanBePurgedWithoutStartingWork(recovery: Int) async throws
    {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: [uid("asset-a")]
        )
        try Data("not-json".utf8).write(to: harness.layout.stateFileURL)

        await harness.lifecycle.start()
        await harness.lifecycle.setFaceRecognition(true, intent: 1)
        #expect(try Data(contentsOf: harness.layout.stateFileURL) == Data("not-json".utf8))

        let snapshot = await harness.lifecycle.currentSnapshot()
        let status = MLSmartSearchPresentation(snapshot: snapshot)
        #expect(status.statusText == L10n.string("mlsearch.purge_incomplete"))
        #expect(snapshot.needsRemovalConfirmation && snapshot.removal == .unknown)
        #expect(!snapshot.hasUsableCatalog)
        #expect(!snapshot.settingsSwitchDisabled(isStarting: false), "The switch can open removal confirmation")
        #expect(!status.canRetry && !snapshot.isSearchAvailable)
        #expect(await harness.lifecycle.performBackgroundCatchUp() == .deferred)
        #expect(harness.provider.builtCount == 0)
        #expect(harness.transport.downloadCount == 0)

        if recovery == 0 {
            await harness.lifecycle.disableAndPurge()
        } else {
            try harness.stateStore.save(.init(pendingOperation: .purge))
            if recovery == 1 {
                await harness.lifecycle.noteSettingsVisible()
            } else {
                await harness.lifecycle.noteConditionsChanged()
            }
        }
        #expect(await harness.lifecycle.currentSnapshot().phase == .disabled)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.rootDirectory.path))
    }

    @Test func failedSwitchJournalKeepsOldModelServing() async throws {
        let payloadA = Data("model-a-bytes".utf8)
        let payloadB = Data("model-b-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payloadA)
        let (entryB, urlB) = downloadableEntry(id: "model-b", payload: payloadB)
        let assets = (0..<4).map { uid("asset-\($0)") }
        let (harness, flaky) = try makeFlakyHarness(
            catalog: MLModelCatalog(entries: [entryA, entryB]),
            payloads: [urlA: payloadA, urlB: payloadB],
            assets: assets
        )
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))

        // The switch journal cannot be written: the switch must never have happened.
        flaky.setFailing(true)
        await harness.lifecycle.select(entryB.id)

        #expect(await waitForStorageFailure(harness))
        let snapshot = await harness.lifecycle.currentSnapshot()
        #expect(snapshot.selectedModelID == entryA.id)
        #expect(try flaky.load()?.selectedModelID == entryA.id)
        #expect(try flaky.load()?.pendingOperation == nil)
        // The active epoch remains queryable because an unjournaled switch retires nothing.
        let results = try await harness.lifecycle.search("anything", limit: 3)
        #expect(results.descriptor == entryA.descriptor)
        #expect(harness.storeProvider.store.count(for: entryA.descriptor) == assets.count)

        flaky.setFailing(false)
        await harness.lifecycle.retry()
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        #expect(await harness.lifecycle.currentSnapshot().selectedModelID == entryB.id)
        #expect(try flaky.load()?.activatedDescriptor == entryB.descriptor)
    }

    @Test(arguments: [true, false]) func failedPurgeJournalDeletesNothingAndRetryCompletesThePurge(
        catalogFails: Bool
    ) async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let assets = (0..<3).map { uid("asset-\($0)") }
        let (initial, flaky) = try makeFlakyHarness(
            catalog: MLModelCatalog(entries: [entryA]),
            payloads: [urlA: payload],
            assets: assets
        )
        defer { try? FileManager.default.removeItem(at: initial.layout.rootDirectory) }

        await initial.lifecycle.start()
        await initial.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(initial, total: assets.count))

        await initial.lifecycle.shutdown()
        let gate = OneShotEmbeddingBarrier()
        await gate.arm()
        let catalog = MLModelCatalog(entries: [entryA])
        let next = try makeHarness(
            catalog: catalog, payloads: [urlA: payload], assets: assets, root: initial.layout.rootDirectory,
            stateStoreOverride: flaky,
            catalogProvider: FailingOnceCatalogProvider(catalog, gate: gate, fails: catalogFails))
        let startup = Task { await next.lifecycle.start() }
        await gate.waitUntilBlocked()
        flaky.setFailing(true, error: CocoaError(.fileWriteOutOfSpace))
        await next.lifecycle.disableAndPurge()
        let before = await next.lifecycle.currentSnapshot()
        await gate.release()
        await startup.value
        #expect(await next.lifecycle.currentSnapshot() == before)
        await next.lifecycle.retry()
        #expect(await next.lifecycle.currentSnapshot() == before)
        let harness = next
        for error in [
            CocoaError(.fileWriteOutOfSpace), CocoaError(.fileWriteNoPermission), CocoaError(.fileWriteUnknown),
        ] {
            flaky.setFailing(true, error: error)
            await harness.lifecycle.disableAndPurge()
            let pending = await harness.lifecycle.currentSnapshot()
            #expect(pending.removal == .pending && !MLSmartSearchPresentation(snapshot: pending).canRetry)
            #expect(try flaky.load()?.isEnabled == true)
            #expect(FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entryA.id).path))
            await harness.lifecycle.noteSettingsVisible()
            #expect(await harness.lifecycle.currentSnapshot().removal == .pending)
        }
        flaky.setFailing(false)
        await harness.lifecycle.noteConditionsChanged()
        #expect(await harness.lifecycle.currentSnapshot().phase == .disabled)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.rootDirectory.path))
        await harness.lifecycle.enable(with: entryA.id)
        try #require(await harness.lifecycle.currentSnapshot().isEnabled)
        flaky.setFailing(true)
        await harness.lifecycle.disableAndPurge()

        // Unjournaled purge must not delete a single file; a crash here would otherwise
        // leave an untracked half-purge.
        #expect(await waitForStorageFailure(harness))
        #expect(FileManager.default.fileExists(atPath: harness.layout.rootDirectory.path))
        #expect(FileManager.default.fileExists(atPath: harness.layout.modelDirectory(for: entryA.id).path))
        #expect(try flaky.load()?.isEnabled == true)

        flaky.setFailing(false)
        await harness.lifecycle.retry()
        #expect(await harness.lifecycle.currentSnapshot().phase == .disabled)
        #expect(!FileManager.default.fileExists(atPath: harness.layout.rootDirectory.path))
    }

    @Test func shutdownClosesStoreStopsIndexingAndRefusesNewWork() async throws {
        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let assets = (0..<6).map { uid("asset-\($0)") }
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: assets)
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitForCompleteIndex(harness, total: assets.count))
        let sessionsBefore = harness.provider.builtCount

        await harness.lifecycle.shutdown()

        // Store handle closed (SQLite/WAL in production), and every subsequent intent is a
        // no-op: no new sessions, no downloads, queries honestly unavailable.
        #expect(harness.storeProvider.closeCount == 1)
        await harness.lifecycle.enable(with: entryA.id)
        await harness.lifecycle.retry()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(harness.provider.builtCount == sessionsBefore)
        await #expect(throws: MLSmartSearchQueryError.unavailable) {
            _ = try await harness.lifecycle.search("query", limit: 3)
        }
        // Idempotent.
        await harness.lifecycle.shutdown()
        #expect(harness.storeProvider.closeCount == 1)
    }

    @Test func shutdownAwaitsTheRunningIndexPassBeforeReturning() async throws {
        /// Session whose index pass blocks until released; stands in for CoreML mid-inference.
        final class BlockingIndexSession: WholePassSession, @unchecked Sendable {
            let descriptor: MLModelDescriptor
            private let lock = NSLock()
            private var releaseIndex: CheckedContinuation<Void, Never>?
            private var released = false
            private(set) var indexStarted = false

            init(descriptor: MLModelDescriptor) { self.descriptor = descriptor }

            func index(_ assets: [PhotoUID], observer: MLIndexPassObserver) async -> MLIndexPassOutcome {
                lock.withLock { indexStarted = true }
                await withCheckedContinuation { continuation in
                    let alreadyReleased = lock.withLock {
                        if released { return true }
                        releaseIndex = continuation
                        return false
                    }
                    if alreadyReleased { continuation.resume() }
                }
                return MLIndexPassOutcome(
                    report: MLIndexBatchReport(),
                    ranToCompletion: false,
                    newPermanentFailures: [],
                    progress: MLIndexProgress(phase: .idle, descriptor: descriptor)
                )
            }

            func release() {
                let continuation = lock.withLock {
                    released = true
                    let c = releaseIndex
                    releaseIndex = nil
                    return c
                }
                continuation?.resume()
            }

            var started: Bool { lock.withLock { indexStarted } }

            func search(_ text: String, limit: Int) async throws -> MLSearchResults {
                MLSearchResults(descriptor: descriptor, queryText: text, results: [])
            }
            func releaseMemory() async {}
            func shutdown() async {}
        }

        let payload = Data("model-a-bytes".utf8)
        let (entryA, urlA) = downloadableEntry(id: "model-a", payload: payload)
        let harness = try makeHarness(
            catalog: MLModelCatalog(entries: [entryA]), payloads: [urlA: payload], assets: [uid("a")])
        defer { try? FileManager.default.removeItem(at: harness.layout.rootDirectory) }

        let blocking = BlockingIndexSession(descriptor: entryA.descriptor)
        harness.provider.sessionOverride = { _ in blocking }

        await harness.lifecycle.start()
        await harness.lifecycle.enable(with: entryA.id)
        #expect(await waitUntil { blocking.started })

        let done = Completion()
        let shutdownTask = Task { [lifecycle = harness.lifecycle] in
            await lifecycle.shutdown()
            done.mark()
        }
        // The index pass is still blocked: shutdown must not complete yet (this is exactly
        // the sign-out/purge race; deleting files under a running pass).
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!done.isDone)

        blocking.release()
        await shutdownTask.value
        #expect(done.isDone)
        #expect(harness.storeProvider.closeCount == 1)
    }

    private final class Completion: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func mark() { lock.withLock { done = true } }
        var isDone: Bool { lock.withLock { done } }
    }
}
