import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// An internal failure shows the text of the old backend error and stores the same row (#1159).
final class InternalFailurePersistedRecordTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "internal-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The text of every case, as the backend error that it replaces wrote it. These texts are stored in the detail of
    /// a row and shown to a person, so they stay as they are.
    private static let texts: [UploadError.InternalFailure: String] = [
        .localStateUnavailable: L10n.string("backup.error_local_state_unavailable"),
        .sourceRecoveryUnavailable: "Backup source recovery is unavailable",
        .preflightClassificationIncomplete: "Backup preflight classification was incomplete",
        .exclusionsUnavailable: "Backup exclusions are unavailable",
        .stateNotRead: "Backup state could not be read",
        .stateBatchNotRead: "Backup state batch could not be read",
        .stateNotSaved: "Backup state could not be saved",
        .stateNotUpdated: "Backup state could not be updated",
        .completionStateNotSaved: "Backup completion state could not be saved",
        .identityManifestNotUpdated: "Upload identity manifest could not be updated",
        .editJournalNotWritten: "Edit replacement journal could not be written",
        .pendingHandoffNotSaved: "Pending handoff could not be persisted",
        .remoteCommitReconciliationNotSaved: "Remote commit reconciliation could not be persisted",
        .secondaryReconciliationNotSaved: "Secondary reconciliation could not be persisted",
        .queueNotUploading: "Backup queue could not enter uploading state",
        .queueNotUpdated: "Backup queue could not be updated",
        .deletionJournalUnavailable: "Deletion journal is unavailable",
        .uploadDecisionWithoutTransport: "Scoped upload decision returned without transport",
        .manualSettlementUnavailable: "Durable manual upload settlement is unavailable.",
        .identityResolverUnavailable: "Upload identity resolver is unavailable for settlement.",
        .receiptBacksTheUpload: "Remote upload receipt exists; byte upload is not retryable.",
        .byteUploadBlocked: "Durable manual upload settlement is unavailable; byte upload is blocked.",
        .manualReceiptNotPersisted: "Manual upload receipt could not be persisted.",
        .managerReleased: "Upload manager was released before receipt persistence.",
        .deletionCheckPending: L10n.string("backup.issue_deletion_check"),
        .remoteDraftExists: L10n.string("upload.error_remote_draft"),
        .remoteInconsistent: L10n.string("upload.error_remote_inconsistent"),
        .remoteCopyNotFinal: L10n.string("upload.error_remote_copy_not_final"),
        .relatedPhotosUnavailable: "Related photos of the main photo are unavailable",
        .duplicateIndexUnavailable: "Remote duplicate index is unavailable",
        .duplicateIndexCheckpointNotSaved: "Remote duplicate index checkpoint could not be saved",
        .duplicateIndexNotSaved: "Remote duplicate index could not be saved",
        .duplicateIndexChangesNotSaved: "Remote duplicate index changes could not be saved",
        .identityManifestNotRead: "Upload identity manifest could not be read",
        .duplicateMergeJournalNotUpdated: "Duplicate merge journal could not be updated",
        .mergedDuplicateServerCopyMissing: "No copy of the merged duplicates is on the server",
        .mergedDuplicateLibraryCopyMissing: "No copy of the merged duplicates is in the library",
        .invalidPrecomputedDigest: "Invalid precomputed SHA-1 digest",
        .restoredCompoundCheckingUnavailable: "Restored compound checking is unavailable",
        .noUploadDecisionReceivedRemoteCommit:
            "Upload decision scope received a remote commit for a no-upload decision",
        .uploadDecisionWithoutReceipt: "Upload decision scope ended without a remote commit receipt",
        .copyRoleUnavailable: "The role of a copy with these bytes is unavailable",
        .dedupeProtectionUnavailable: "Duplicate protection is unavailable; upload cannot start safely.",
        .linkVisibilityIncomplete: "The link visibility response is incomplete",
        .photoTagResultOmitted: "SDK omitted the photo tag result",
        .networkReservationMissing: "The upload started without its network reservation",
        .upgradeIdentityStoreNotOpened: "The upgrade identity store did not open",
        .syntheticPhotoUnknown: "Unexpected synthetic photo",
        .photoKitExportFileNotCreated: "PhotoKit export file could not be created",
        .photoResolverUnexpectedSource(kind: .fileURL):
            "photo resolver received source kind \(UploadSourceIdentity.Kind.fileURL.rawValue)",
        .backupResolverUnsupportedSource(kind: .fileURL):
            "unsupported backup source kind \(UploadSourceIdentity.Kind.fileURL.rawValue)",
    ]

    /// The class of every case, written out: a failed read or write of a store or file is a local state; a refusal, a
    /// wait for the remote library, an answer of it that the build cannot use and a defect of the app are unknown.
    private static let causes: [UploadError.InternalFailure: FailureCause] = [
        .localStateUnavailable: .localState,
        .sourceRecoveryUnavailable: .localState,
        .preflightClassificationIncomplete: .localState,
        .exclusionsUnavailable: .localState,
        .stateNotRead: .localState,
        .stateBatchNotRead: .localState,
        .stateNotSaved: .localState,
        .stateNotUpdated: .localState,
        .completionStateNotSaved: .localState,
        .identityManifestNotUpdated: .localState,
        .editJournalNotWritten: .localState,
        .pendingHandoffNotSaved: .localState,
        .remoteCommitReconciliationNotSaved: .localState,
        .secondaryReconciliationNotSaved: .localState,
        .queueNotUploading: .localState,
        .queueNotUpdated: .localState,
        .deletionJournalUnavailable: .unknown,
        .uploadDecisionWithoutTransport: .unknown,
        .manualSettlementUnavailable: .localState,
        .identityResolverUnavailable: .unknown,
        .receiptBacksTheUpload: .unknown,
        .byteUploadBlocked: .localState,
        .manualReceiptNotPersisted: .localState,
        .managerReleased: .unknown,
        .deletionCheckPending: .unknown,
        .remoteDraftExists: .unknown,
        .remoteInconsistent: .unknown,
        .remoteCopyNotFinal: .unknown,
        .relatedPhotosUnavailable: .unknown,
        .duplicateIndexUnavailable: .unknown,
        .duplicateIndexCheckpointNotSaved: .localState,
        .duplicateIndexNotSaved: .localState,
        .duplicateIndexChangesNotSaved: .localState,
        .identityManifestNotRead: .localState,
        .duplicateMergeJournalNotUpdated: .localState,
        .mergedDuplicateServerCopyMissing: .unknown,
        .mergedDuplicateLibraryCopyMissing: .unknown,
        .invalidPrecomputedDigest: .localState,
        .restoredCompoundCheckingUnavailable: .unknown,
        .noUploadDecisionReceivedRemoteCommit: .unknown,
        .uploadDecisionWithoutReceipt: .unknown,
        .copyRoleUnavailable: .unknown,
        .dedupeProtectionUnavailable: .unknown,
        .linkVisibilityIncomplete: .unknown,
        .photoTagResultOmitted: .unknown,
        .networkReservationMissing: .unknown,
        .upgradeIdentityStoreNotOpened: .localState,
        .syntheticPhotoUnknown: .unknown,
        .photoKitExportFileNotCreated: .localState,
        .photoResolverUnexpectedSource(kind: .fileURL): .unknown,
        .backupResolverUnsupportedSource(kind: .fileURL): .unknown,
    ]

    func testEveryInternalFailureKeepsTheTextOfTheBackendErrorItReplaces() {
        XCTAssertEqual(
            Set(UploadError.InternalFailure.allCases), Set(Self.texts.keys), "a new case needs its text here")
        XCTAssertEqual(
            Set(UploadError.InternalFailure.allCases), Set(Self.causes.keys), "a new case needs its class here")
        for failure in UploadError.InternalFailure.allCases {
            let message = Self.texts[failure]
            XCTAssertEqual(failure.message, message, "\(failure)")
            let cause = Self.causes[failure]
            XCTAssertEqual(failure.failureCause, cause, "\(failure)")
            XCTAssertEqual(UploadError.internalFailure(failure).errorDescription, message, "\(failure)")
            XCTAssertEqual(UploadError.internalFailure(failure).failureCause, cause, "\(failure)")
            XCTAssertEqual(
                UploadError.internalFailure(failure).errorDescription,
                UploadError.backend(message ?? "").errorDescription, "\(failure)")
        }
    }

    /// The switch below names every case of the enum and has no `default`, so a new case does not compile until it
    /// appears here. Each arm falls into the next, so one pass visits every declared case, whatever `allCases`
    /// holds. The checks then fail with the case name unless the case is in `allCases` and in both tables (#1618).
    func testEveryDeclaredInternalFailureIsListedInAllCasesAndInBothTables() {
        var visited: [UploadError.InternalFailure] = []
        func visit(_ failure: UploadError.InternalFailure) {
            visited.append(failure)
            XCTAssertTrue(
                UploadError.InternalFailure.allCases.contains(failure), "\(failure) is missing from allCases")
            XCTAssertNotNil(Self.texts[failure], "\(failure) has no text in the texts table")
            XCTAssertNotNil(Self.causes[failure], "\(failure) has no class in the causes table")
        }

        switch UploadError.InternalFailure.localStateUnavailable {
        case .localStateUnavailable:
            visit(.localStateUnavailable)
            fallthrough
        case .sourceRecoveryUnavailable:
            visit(.sourceRecoveryUnavailable)
            fallthrough
        case .preflightClassificationIncomplete:
            visit(.preflightClassificationIncomplete)
            fallthrough
        case .exclusionsUnavailable:
            visit(.exclusionsUnavailable)
            fallthrough
        case .stateNotRead:
            visit(.stateNotRead)
            fallthrough
        case .stateBatchNotRead:
            visit(.stateBatchNotRead)
            fallthrough
        case .stateNotSaved:
            visit(.stateNotSaved)
            fallthrough
        case .stateNotUpdated:
            visit(.stateNotUpdated)
            fallthrough
        case .completionStateNotSaved:
            visit(.completionStateNotSaved)
            fallthrough
        case .identityManifestNotUpdated:
            visit(.identityManifestNotUpdated)
            fallthrough
        case .editJournalNotWritten:
            visit(.editJournalNotWritten)
            fallthrough
        case .pendingHandoffNotSaved:
            visit(.pendingHandoffNotSaved)
            fallthrough
        case .remoteCommitReconciliationNotSaved:
            visit(.remoteCommitReconciliationNotSaved)
            fallthrough
        case .secondaryReconciliationNotSaved:
            visit(.secondaryReconciliationNotSaved)
            fallthrough
        case .queueNotUploading:
            visit(.queueNotUploading)
            fallthrough
        case .queueNotUpdated:
            visit(.queueNotUpdated)
            fallthrough
        case .deletionJournalUnavailable:
            visit(.deletionJournalUnavailable)
            fallthrough
        case .uploadDecisionWithoutTransport:
            visit(.uploadDecisionWithoutTransport)
            fallthrough
        case .manualSettlementUnavailable:
            visit(.manualSettlementUnavailable)
            fallthrough
        case .identityResolverUnavailable:
            visit(.identityResolverUnavailable)
            fallthrough
        case .receiptBacksTheUpload:
            visit(.receiptBacksTheUpload)
            fallthrough
        case .byteUploadBlocked:
            visit(.byteUploadBlocked)
            fallthrough
        case .manualReceiptNotPersisted:
            visit(.manualReceiptNotPersisted)
            fallthrough
        case .managerReleased:
            visit(.managerReleased)
            fallthrough
        case .deletionCheckPending:
            visit(.deletionCheckPending)
            fallthrough
        case .remoteDraftExists:
            visit(.remoteDraftExists)
            fallthrough
        case .remoteInconsistent:
            visit(.remoteInconsistent)
            fallthrough
        case .remoteCopyNotFinal:
            visit(.remoteCopyNotFinal)
            fallthrough
        case .relatedPhotosUnavailable:
            visit(.relatedPhotosUnavailable)
            fallthrough
        case .duplicateIndexUnavailable:
            visit(.duplicateIndexUnavailable)
            fallthrough
        case .duplicateIndexCheckpointNotSaved:
            visit(.duplicateIndexCheckpointNotSaved)
            fallthrough
        case .duplicateIndexNotSaved:
            visit(.duplicateIndexNotSaved)
            fallthrough
        case .duplicateIndexChangesNotSaved:
            visit(.duplicateIndexChangesNotSaved)
            fallthrough
        case .identityManifestNotRead:
            visit(.identityManifestNotRead)
            fallthrough
        case .duplicateMergeJournalNotUpdated:
            visit(.duplicateMergeJournalNotUpdated)
            fallthrough
        case .mergedDuplicateServerCopyMissing:
            visit(.mergedDuplicateServerCopyMissing)
            fallthrough
        case .mergedDuplicateLibraryCopyMissing:
            visit(.mergedDuplicateLibraryCopyMissing)
            fallthrough
        case .invalidPrecomputedDigest:
            visit(.invalidPrecomputedDigest)
            fallthrough
        case .restoredCompoundCheckingUnavailable:
            visit(.restoredCompoundCheckingUnavailable)
            fallthrough
        case .noUploadDecisionReceivedRemoteCommit:
            visit(.noUploadDecisionReceivedRemoteCommit)
            fallthrough
        case .uploadDecisionWithoutReceipt:
            visit(.uploadDecisionWithoutReceipt)
            fallthrough
        case .copyRoleUnavailable:
            visit(.copyRoleUnavailable)
            fallthrough
        case .dedupeProtectionUnavailable:
            visit(.dedupeProtectionUnavailable)
            fallthrough
        case .linkVisibilityIncomplete:
            visit(.linkVisibilityIncomplete)
            fallthrough
        case .photoTagResultOmitted:
            visit(.photoTagResultOmitted)
            fallthrough
        case .networkReservationMissing:
            visit(.networkReservationMissing)
            fallthrough
        case .upgradeIdentityStoreNotOpened:
            visit(.upgradeIdentityStoreNotOpened)
            fallthrough
        case .syntheticPhotoUnknown:
            visit(.syntheticPhotoUnknown)
            fallthrough
        case .photoKitExportFileNotCreated:
            visit(.photoKitExportFileNotCreated)
            fallthrough
        case .photoResolverUnexpectedSource:
            visit(.photoResolverUnexpectedSource(kind: .fileURL))
            fallthrough
        case .backupResolverUnsupportedSource:
            visit(.backupResolverUnsupportedSource(kind: .fileURL))
        }

        XCTAssertEqual(Set(visited), Set(UploadError.InternalFailure.allCases))
        XCTAssertEqual(
            UploadError.InternalFailure.allCases.count, Set(UploadError.InternalFailure.allCases).count,
            "allCases lists a case twice")
    }

    /// Runs one photo through the runner whose upload fails with `error`, and returns the stored `lastError` and state.
    private func storedRow(
        after error: any Error, mode: BackupSyncRunner.DrainMode = .waitForScheduledRetries
    ) async throws -> (lastError: String?, state: UploadBackupSyncQueueState?, attempts: Int, updatedAt: Date?) {
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent(UUID().uuidString + ".sqlite")))
        defer { queue.close() }
        let clock = BackupTestClock()
        let resolver = ScriptedBackupResolver(defaultModified: clock.now.addingTimeInterval(-3600))
        let preflight = UploadBackupPreflightIndex(store: MemoryBackupStateStore(), now: { clock.now })
        let pipeline = UploadDedupePipeline(
            store: FakeIdentityStore(), hasher: FakeHasher(), checker: FakeChecker(),
            resourceCoordinator: .shared, now: { clock.now })
        let entry = UploadBackupSyncQueueEntry(
            source: .file(URL(fileURLWithPath: "/backup/failing.jpg")),
            revision: UploadBackupRevision(date: resolver.defaultModified), originalFilename: "failing.jpg",
            byteCount: 4, state: .discovered, attempts: 0, updatedAt: clock.now.addingTimeInterval(-60))
        XCTAssertTrue(queue.upsert(entry))
        let runner = BackupSyncRunner(
            queue: queue, preflight: preflight, resolver: resolver, identityResolver: pipeline,
            uploader: ThrowingUploader(error: error), tagAdder: SpyTagAdder(),
            configuration: BackupSyncRunner.Configuration(
                retry: BackupRetryPolicy(baseDelay: 1, maxDelay: 1, maxAttempts: 1),
                throttle: BackupThrottlePolicy(baseConcurrency: 1)),
            clock: clock, now: { clock.now }, remoteCopyWaitJitter: { 0 })
        _ = await runner.runUntilDrained(mode: mode)
        let row = try queue.entry(for: entry.source, revision: entry.revision)
        return (row?.lastError, row?.state, row?.attempts ?? 0, row?.updatedAt)
    }

    /// The record that the runner stores for an internal failure equals the record of the backend error with the same text.
    /// In the default mode of a one-shot drain this holds for every case: a copy at Proton that is not final yet parks
    /// after its attempts too, so the drain ends (#1627).
    func testTheStoredRowOfAnInternalFailureEqualsTheRowOfTheBackendErrorItReplaces() async throws {
        for failure in UploadError.InternalFailure.allCases {
            let message = try XCTUnwrap(Self.texts[failure], "\(failure)")
            let before = try await storedRow(after: UploadError.backend(message))
            let after = try await storedRow(after: UploadError.internalFailure(failure))

            XCTAssertEqual(after.state, before.state, "the item parks the same way: \(failure)")
            // The encoder writes the keys of the record in no fixed order, so two equal records differ in their bytes.
            // The record that each row decodes to is the value that the app reads.
            let record = try XCTUnwrap(BackupIssueRecord.decode(after.lastError), "\(failure)")
            XCTAssertEqual(record, BackupIssueRecord.decode(before.lastError), "the stored record is equal: \(failure)")
            XCTAssertEqual(record.kind, .remoteService, "the persisted kind of a backend failure: \(failure)")
            XCTAssertEqual(record.detail, message, "\(failure)")
        }
    }

    /// In a library pass, a copy at Proton that is not final yet does not park like the backend error it replaces:
    /// after one pass the row stays runnable, spends no attempt, and carries its first wait (#1609, #1627).
    func testACopyThatIsNotFinalYetWaitsInALibraryPassInsteadOfParkingLikeTheBackendError() async throws {
        let failure = UploadError.InternalFailure.remoteCopyNotFinal
        let message = try XCTUnwrap(Self.texts[failure], "\(failure)")
        let before = try await storedRow(after: UploadError.backend(message), mode: .eligibleOnly)
        let after = try await storedRow(after: UploadError.internalFailure(failure), mode: .eligibleOnly)

        XCTAssertEqual(before.state, .failed, "the backend error still parks after its one attempt")
        XCTAssertEqual(after.state, .discovered, "the copy that is not final yet waits, it never parks")
        XCTAssertEqual(after.attempts, 0, "the wait spends no attempt")
        let record = try XCTUnwrap(BackupIssueRecord.decode(after.lastError))
        XCTAssertEqual(record.kind, .remoteService)
        XCTAssertEqual(record.detail, message)
        XCTAssertEqual(record.automaticRetryAttempt, 1)
        XCTAssertNotNil(record.waitingSince, "the wait keeps its start")
        let next = try XCTUnwrap(record.nextAttemptAt, "the wait schedules its next check")
        XCTAssertEqual(after.updatedAt, next, "the row becomes due exactly at the next check")
    }

    /// The other producers of an incomplete duplicate answer (an active row without a link, a main photo without a
    /// remote reference) can never clear by waiting: also in a library pass they park like the backend error (#1627).
    func testAnInconsistentRemoteAnswerParksInALibraryPassLikeTheBackendError() async throws {
        let failure = UploadError.InternalFailure.remoteInconsistent
        let message = try XCTUnwrap(Self.texts[failure], "\(failure)")
        let before = try await storedRow(after: UploadError.backend(message), mode: .eligibleOnly)
        let after = try await storedRow(after: UploadError.internalFailure(failure), mode: .eligibleOnly)

        XCTAssertEqual(after.state, .failed)
        XCTAssertEqual(after.state, before.state)
        XCTAssertEqual(BackupIssueRecord.decode(after.lastError), BackupIssueRecord.decode(before.lastError))
    }

    /// The texts come from the catalog that the app reads: the stored wait detail is neutral, and the incomplete answer
    /// keeps its earlier text (#1627).
    func testTheWaitTextIsNeutralAndTheIncompleteAnswerKeepsItsText() throws {
        XCTAssertEqual(
            try catalogTranslation(of: "upload.error_remote_copy_not_final", language: "en"),
            "The copy at Proton is not complete yet. It will be checked again later.")
        XCTAssertEqual(
            try catalogTranslation(of: "upload.error_remote_copy_not_final", language: "de"),
            "Die Kopie bei Proton ist noch nicht vollständig. Sie wird später erneut geprüft.")
        XCTAssertEqual(
            try catalogTranslation(of: "upload.error_remote_inconsistent", language: "en"),
            "Proton reported an incomplete duplicate state. Try again later.")
        XCTAssertEqual(
            try catalogTranslation(of: "upload.error_remote_inconsistent", language: "de"),
            "Proton hat einen unvollständigen Duplikatstatus gemeldet. Versuche es später erneut.")
        XCTAssertEqual(
            UploadError.InternalFailure.remoteCopyNotFinal.message, L10n.string("upload.error_remote_copy_not_final"))
    }
}

/// Fails every upload with one error. The other calls answer like the mock uploader.
private final class ThrowingUploader: PhotoUploading, @unchecked Sendable {
    private let inner = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
    private let error: any Error

    init(error: any Error) { self.error = error }

    var capabilities: UploadBackendCapabilities { inner.capabilities }

    func reserveNetwork(allowsExpensiveNetwork: Bool) async throws -> UploadNetworkReservation {
        try await inner.reserveNetwork(allowsExpensiveNetwork: allowsExpensiveNetwork)
    }

    func upload(
        _ request: PhotoUploadRequest, onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        throw error
    }

    func cancel(token: UUID) async { await inner.cancel(token: token) }
    func pause(token: UUID) async throws { try await inner.pause(token: token) }
    func resume(token: UUID) async throws { try await inner.resume(token: token) }
}
