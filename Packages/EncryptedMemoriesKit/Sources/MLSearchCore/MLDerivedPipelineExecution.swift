import Foundation
import PhotosCore

public struct MLPipelineExecutionKey: Codable, Equatable, Hashable, Sendable {
    public let accountIdentifier: String
    public let pipelineID: MLPipelineID
    public let schemaVersion: Int
    public let artifacts: Set<MLDerivedArtifactIdentity>

    public init(
        accountIdentifier: String,
        pipelineID: MLPipelineID,
        schemaVersion: Int,
        artifacts: Set<MLDerivedArtifactIdentity>
    ) throws {
        guard !accountIdentifier.isEmpty, schemaVersion > 0, !artifacts.isEmpty,
            artifacts.allSatisfy({ $0.pipelineID == pipelineID })
        else {
            throw MLDerivedPipelineContractError.invalidExecutionKey
        }
        self.accountIdentifier = accountIdentifier
        self.pipelineID = pipelineID
        self.schemaVersion = schemaVersion
        self.artifacts = artifacts
    }
}

public struct MLPipelineAssetRevision: Codable, Equatable, Hashable, Sendable {
    public let uid: PhotoUID
    public let sourceRevision: String

    public init(uid: PhotoUID, sourceRevision: String) throws {
        guard !sourceRevision.isEmpty else {
            throw MLDerivedPipelineContractError.invalidSourceRevision
        }
        self.uid = uid
        self.sourceRevision = sourceRevision
    }
}

public struct MLDerivedPipelineWorkItem: Codable, Equatable, Hashable, Sendable {
    public let asset: MLPipelineAssetRevision
    public let artifact: MLDerivedArtifactIdentity
    public let attempts: Int

    public init(asset: MLPipelineAssetRevision, artifact: MLDerivedArtifactIdentity, attempts: Int = 0) {
        self.asset = asset
        self.artifact = artifact
        self.attempts = max(0, attempts)
    }
}

public struct MLAssetAnalysisPlan: Sendable, Equatable {
    public let asset: MLPipelineAssetRevision
    public let workItems: [MLDerivedPipelineWorkItem]

    public init(asset: MLPipelineAssetRevision, workItems: [MLDerivedPipelineWorkItem]) throws {
        guard !workItems.isEmpty, workItems.allSatisfy({ $0.asset == asset }) else {
            throw MLDerivedPipelineContractError.invalidAnalysisPlan
        }
        self.asset = asset
        self.workItems = workItems
    }
}

public enum MLPipelineSkipReason: String, Codable, Equatable, Hashable, Sendable {
    case sourceRemoved
    case sourceUnavailable
    case unsupportedMedia
    case unsupportedCapability
    case emptyOutput
    case belowConfidenceThreshold
}

public enum MLPipelineFailureReason: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case sourceCorrupt
    case invalidArtifactContract
    case invalidExecutorResult
    case analysisFailed
    case retryLimitReached
}

public enum MLPipelineDeferralReason: String, Codable, Equatable, Hashable, Sendable {
    case sourceNotResident
    /// Another stage of the same photo must settle first.
    case dependencyNotSettled
    case requestCancelled
}

public enum MLPipelineSuspensionReason: String, Codable, Equatable, Hashable, Sendable {
    case requestCancelled
    case resourcePolicy
    case thermal
    case lowPower
    case memoryPressure
    case insufficientStorage
    case userVisibleWork
}

public struct MLDerivedPipelineOutput: Codable, Equatable, Sendable {
    /// Encoded artifact payload before persistence encryption. Stores must encrypt this value
    /// before it reaches disk and decrypt it only for an explicit artifact read.
    public let payload: Data
    public let normalizedSearchTokens: [String]

    public init(payload: Data, normalizedSearchTokens: [String] = []) {
        self.payload = payload
        self.normalizedSearchTokens = Array(Set(normalizedSearchTokens.filter { !$0.isEmpty })).sorted()
    }
}

public enum MLPipelineStageOutcome: Equatable, Sendable {
    case completed(MLDerivedPipelineOutput)
    /// A request ran successfully and found nothing. This is a durable successful completion, not
    /// a skip or failure, and prevents the same empty request from being repeated forever.
    case completedEmpty
    case skipped(MLPipelineSkipReason)
    /// The input can be retried later without consuming the failure retry budget.
    case deferred(reason: MLPipelineDeferralReason, retryAfter: Date?)
    case retryableFailure(reason: MLPipelineFailureReason, retryAfter: Date?)
    case permanentInputFailure(reason: MLPipelineFailureReason)
    case cancelled
    case suspended(MLPipelineSuspensionReason)
}

extension MLPipelineStageOutcome {
    var consumesAttempt: Bool {
        switch self {
        case .deferred, .suspended, .cancelled: false
        default: true
        }
    }
}

public struct MLPipelineStageResult: Equatable, Sendable {
    public let workItem: MLDerivedPipelineWorkItem
    public let outcome: MLPipelineStageOutcome

    public init(workItem: MLDerivedPipelineWorkItem, outcome: MLPipelineStageOutcome) {
        self.workItem = workItem
        self.outcome = outcome
    }
}

public protocol MLDerivedPipelineExecutor: Sendable {
    /// Executes every requested stage over one bounded decoded input. Results remain independent:
    /// one optional request failing must not discard another stage's durable output.
    func execute(_ plan: MLAssetAnalysisPlan) async -> [MLPipelineStageResult]
}

public struct MLDerivedPipelineProgress: Codable, Equatable, Sendable {
    public let total: Int
    public let completed: Int
    public let skipped: Int
    public let permanentFailure: Int
    public let retryPending: Int
    /// Unique assets with at least one genuine permanent analysis failure. Optional unsupported
    /// requests, removed sources and empty results never contribute to this user-facing count.
    public let unavailableAssets: Int
    public let generation: UInt64

    public init(
        total: Int,
        completed: Int,
        skipped: Int,
        permanentFailure: Int,
        retryPending: Int,
        unavailableAssets: Int = 0,
        generation: UInt64
    ) {
        self.total = max(0, total)
        self.completed = max(0, completed)
        self.skipped = max(0, skipped)
        self.permanentFailure = max(0, permanentFailure)
        self.retryPending = max(0, retryPending)
        self.unavailableAssets = max(0, unavailableAssets)
        self.generation = generation
    }

    public var settled: Int { completed + skipped + permanentFailure }
    public var pending: Int { max(0, total - settled) }
    public var isComplete: Bool { total == settled }
}

public struct MLDerivedSearchHit: Equatable, Sendable {
    public let uid: PhotoUID
    public let matchedTokenCount: Int

    public init(uid: PhotoUID, matchedTokenCount: Int) {
        self.uid = uid
        self.matchedTokenCount = matchedTokenCount
    }
}

public enum MLDerivedPipelineStoreError: Error, Equatable, Sendable {
    case storageUnavailable
    case corruptData
}

/// The photos with a stored result of one stage.
public struct MLDerivedStageResults: Equatable, Sendable {
    public let uids: Set<PhotoUID>
    /// False while photos still wait for this stage, also for a retry.
    public let isComplete: Bool

    public init(uids: Set<PhotoUID>, isComplete: Bool) {
        self.uids = uids
        self.isComplete = isComplete
    }
}

public protocol MLDerivedPipelineStore: Sendable {
    /// Idempotently schedules current source revisions. A changed source revision reopens only the
    /// corresponding asset/artifact work row.
    @discardableResult
    func enqueue(_ assets: [MLPipelineAssetRevision], for key: MLPipelineExecutionKey) -> Bool

    /// Returns a bounded, indexed work page. Implementations must not load encrypted payloads here.
    /// Candidate order is a store-owned scheduling policy: a persistent store may select retries by
    /// due time before grouping the bounded page by asset. Callers must not depend on global order.
    func nextWorkBatch(
        for key: MLPipelineExecutionKey,
        limit: Int,
        now: Date
    ) throws -> [MLDerivedPipelineWorkItem]

    /// Commits output and durable outcome together. Observer progress may advance only after this
    /// returns `true`.
    @discardableResult
    func commit(
        _ results: [MLPipelineStageResult],
        for key: MLPipelineExecutionKey,
        now: Date
    ) -> Bool

    func progress(for key: MLPipelineExecutionKey) throws -> MLDerivedPipelineProgress
    func unavailableAssetUIDs(for key: MLPipelineExecutionKey) throws -> Set<PhotoUID>
    func output(
        for uid: PhotoUID,
        artifact: MLDerivedArtifactIdentity,
        accountIdentifier: String
    ) -> MLDerivedPipelineOutput?
    func search(
        normalizedTokens: [String],
        in key: MLPipelineExecutionKey,
        limit: Int
    ) -> [MLDerivedSearchHit]
    /// The photos for which `artifact` stored a result; the encrypted results are not opened. Nil while the stage has no
    /// work at all. Throws when the answer is unknown, so a caller never reads a failure as "no photos".
    func stageResults(
        for artifact: MLDerivedArtifactIdentity, accountIdentifier: String
    ) throws
        -> MLDerivedStageResults?
    /// How many different words `artifact` indexed for a photo; 0 when the stage ended without text, also after a permanent
    /// failure. Nil while its work is open.
    func wordCount(
        for uid: PhotoUID, artifact: MLDerivedArtifactIdentity, accountIdentifier: String
    ) throws -> Int?
    /// Returns `true` when at least one committed token row exists for the key's artifacts under the
    /// account. An unreadable store returns `false`, so callers treat an unknown index as empty.
    func hasIndexedEntries(for key: MLPipelineExecutionKey) -> Bool
    /// Removes artifacts for assets that are no longer present in the authoritative library
    /// inventory. Call only after a complete inventory pass so a partial crawl cannot erase data.
    @discardableResult
    func reconcile(liveUIDs: Set<PhotoUID>, for key: MLPipelineExecutionKey) -> Bool
    func purge(artifact: MLDerivedArtifactIdentity, accountIdentifier: String)
    func purge(pipelineID: MLPipelineID, accountIdentifier: String)
    func close()
}

public extension MLDerivedPipelineStore {
    func close() {}
}

public struct MLDerivedPipelineObserver: Sendable {
    private let progressUpdated: MLLatestEventSink<MLDerivedPipelineProgress>

    public init(progressUpdated: @escaping @Sendable (MLDerivedPipelineProgress) async -> Void = { _ in }) {
        self.progressUpdated = MLLatestEventSink(deliver: progressUpdated)
    }

    func report(_ progress: MLDerivedPipelineProgress) {
        progressUpdated.yield(progress)
    }
}

public enum MLDerivedPipelineStopReason: Equatable, Sendable {
    case drained
    case workQuantumCompleted
    case retryPending
    /// An image or its request was interrupted. Resume it when the next lease permits work.
    case inputReleased
    case policySuspended
    case cancelled
    case storageFailure
}

public struct MLDerivedPipelinePassOutcome: Equatable, Sendable {
    public let reason: MLDerivedPipelineStopReason
    public let progress: MLDerivedPipelineProgress
    /// Keep the interrupted photo separate from the stop reason, which is logged.
    let interrupted: PhotoUID?
    /// The exact request eligible for an immediate retry across resource leases.
    var cancelledRequest: MLDerivedPipelineWorkItem?

    public init(reason: MLDerivedPipelineStopReason, progress: MLDerivedPipelineProgress, interrupted: PhotoUID? = nil)
    {
        self.reason = reason
        self.progress = progress
        self.interrupted = interrupted
    }
}

public enum MLDerivedPipelineContractError: Error, Equatable {
    case invalidExecutionKey
    case invalidSourceRevision
    case invalidAnalysisPlan
}
