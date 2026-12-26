import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// One photo, one group (#1706): every stored row maps to exactly one group, and the counts and the problem list count
/// photos, never queue rows.
final class BackupPhotoGroupTests: XCTestCase {
    private var directory: URL!
    private var store: UploadBackupSyncQueueManifestStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-photo-group-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("queue.sqlite")))
    }

    override func tearDownWithError() throws {
        store?.close()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - The one mapping

    /// Every stored state, with no record and with each kind, maps to one group; the table pins the groups that differ.
    func testEveryStoredStateMapsToExactlyOneGroup() {
        let stored: [BackupIssueKind] = [
            .network, .deviceStorage, .remoteDraft, .remoteDraftStale, .sourceMissing, .permission, .unsupported,
            .remoteService, .localState, .remoteDeletion, .deletedElsewhere, .accountStorage, .unknown,
        ]
        let kinds: [BackupIssueKind?] = [nil] + stored.map { $0 }
        for state in UploadBackupSyncQueueState.allCases {
            for kind in kinds {
                for sourceKind in UploadSourceIdentity.Kind.allCases {
                    let record = kind.map { BackupIssueRecord(kind: $0, detail: "") }
                    let group = BackupPhotoGroup.of(state: state, record: record, sourceKind: sourceKind)
                    XCTAssertEqual(
                        BackupPhotoGroup.allCases.filter { $0 == group }.count, 1,
                        "\(state) \(String(describing: kind)) \(sourceKind)")
                }
            }
        }
        func group(
            _ state: UploadBackupSyncQueueState, _ kind: BackupIssueKind?,
            _ sourceKind: UploadSourceIdentity.Kind = .photoLibraryAsset
        ) -> BackupPhotoGroup {
            BackupPhotoGroup.of(
                state: state, record: kind.map { BackupIssueRecord(kind: $0, detail: "") }, sourceKind: sourceKind)
        }
        XCTAssertEqual(group(.completed, nil), .backedUp)
        XCTAssertEqual(group(.alreadyBackedUp, nil), .backedUp)
        XCTAssertEqual(group(.discovered, nil), .waiting)
        XCTAssertEqual(group(.discovered, .network), .waiting)
        XCTAssertEqual(group(.discovered, .accountStorage), .needsPerson)
        XCTAssertEqual(group(.discovered, .deviceStorage), .needsPerson)
        XCTAssertEqual(group(.discovered, .sourceMissing), .notAvailable, "a photo that only waits for its check")
        XCTAssertEqual(group(.uploading, nil), .waiting)
        XCTAssertEqual(group(.paused, nil), .other, "held by the person")
        XCTAssertEqual(group(.blockedByDraft, .remoteDraft), .waiting)
        XCTAssertEqual(group(.failed, .permission), .needsPerson)
        XCTAssertEqual(group(.failed, .remoteService), .waiting, "the next launch runs a failed row again")
        XCTAssertEqual(group(.failed, nil), .waiting)
        XCTAssertEqual(
            group(.failed, .remoteService, .fileURL), .other, "a folder runs a failed file again only on Back up now")
        XCTAssertEqual(group(.failed, .permission, .fileURL), .needsPerson)
        XCTAssertEqual(group(.failed, .unsupported, .fileURL), .notAvailable)
        XCTAssertEqual(group(.failed, .deletedElsewhere), .deletedInProton)
        XCTAssertEqual(group(.failed, .unsupported), .notAvailable, "a retry at the next launch cannot help")
        XCTAssertEqual(group(.failed, .sourceMissing), .notAvailable)
        XCTAssertEqual(group(.failedPermanent, .deletedElsewhere), .deletedInProton)
        XCTAssertEqual(group(.failedPermanent, .unsupported), .notAvailable)
        XCTAssertEqual(group(.failedPermanent, .sourceMissing), .notAvailable)
        XCTAssertEqual(group(.failedPermanent, .remoteService), .other, "ended after several tries")
        XCTAssertEqual(group(.failedPermanent, .permission), .other, "no further attempt")
        XCTAssertEqual(group(.failedPermanent, nil), .other)
        XCTAssertEqual(group(.sourceMissing, nil), .notAvailable)
        XCTAssertEqual(group(.sourceMissing, .deletedElsewhere), .deletedInProton)
        XCTAssertEqual(group(.dismissedFailure, nil), .other, "hidden by the person")
        XCTAssertEqual(group(.skippedRemoteDeletion, nil), .deletedInProton, "kept deleted, or deleted in Proton")
        XCTAssertEqual(group(.skippedRemoteDeletion, .remoteDeletion), .deletedInProton)
        XCTAssertEqual(group(.failed, .remoteDeletion), .deletedInProton)
    }

    // MARK: - Counts in photos

    /// #1706: the card said 27 while the list showed 15 photos, because each revision of a photo is its own queue row.
    func testPhotoCountsCountEachPhotoOnceByItsNewestRevision() throws {
        seed("deleted-a", revisions: [1, 2, 3], state: .failedPermanent, kind: .deletedElsewhere)
        seed("deleted-b", revisions: [1, 2], state: .failedPermanent, kind: .deletedElsewhere)
        seed("missing", revisions: [1, 2], state: .sourceMissing, kind: .sourceMissing)
        seed("final", revisions: [4, 5], state: .failedPermanent, kind: .remoteDraftStale)
        seed("edited", revisions: [1], state: .completed, kind: nil)
        seed("edited", revisions: [2], state: .discovered, kind: nil)
        seed("older-failure", revisions: [1], state: .failedPermanent, kind: .remoteDraftStale)
        seed("older-failure", revisions: [2], state: .completed, kind: nil)
        seed("safe", revisions: [1], state: .alreadyBackedUp, kind: nil)

        let counts = try XCTUnwrap(store.photoGroupCounts())
        XCTAssertEqual(counts.deletedInProton, 2, "five rows, two photos")
        XCTAssertEqual(counts.notAvailable, 1, "two rows, one photo")
        XCTAssertEqual(counts.other, 1, "two rows, one photo")
        XCTAssertEqual(counts.waiting, 1, "the newest revision decides")
        XCTAssertEqual(counts.backedUp, 2)
        XCTAssertEqual(counts.needsPerson, 0)
        XCTAssertEqual(counts.excluded, 4)
        XCTAssertEqual(
            try XCTUnwrap(store.summary()).listedParked, 3, "the summary counts the newest parked row of each photo")
    }

    /// Rows of one photo at its newest revision (one per resource) count once, in the most urgent group.
    func testResourcesOfOnePhotoAtItsNewestRevisionCountOnce() throws {
        seed("live", revisions: [7], state: .completed, kind: nil, resource: .primary)
        seed("live", revisions: [7], state: .failed, kind: .permission, resource: .livePairedVideo)
        seed("partial", revisions: [7], state: .skippedRemoteDeletion, kind: .remoteDeletion)
        seed("partial", revisions: [7], state: .sourceMissing, kind: .sourceMissing, resource: .livePairedVideo)
        let counts = try XCTUnwrap(store.photoGroupCounts())
        XCTAssertEqual(counts.needsPerson, 1)
        XCTAssertEqual(counts.deletedInProton, 1)
        XCTAssertEqual(counts.keptDeleted, 0, "a missing resource is still a gap")
        XCTAssertEqual(counts.backedUp, 0)
        XCTAssertEqual(BackupProblemSnapshot.listed(in: store)?.counts, [.actionNeeded: 1, .deletedInProton: 1])
    }

    /// #1706: a failed folder file runs again only when the person backs up now, so it never keeps the folder row
    /// waiting without a line; the row says that the backup left a file out.
    func testAFailedFolderFileIsAFinalRowNotARelaunchRetry() throws {
        XCTAssertTrue(
            store.upsert(
                .init(
                    source: .init(kind: .fileURL, identifier: "/folder/a.jpg"), revision: .init(rawValue: 1),
                    originalFilename: "a.jpg", state: .failed,
                    lastError: BackupIssueRecord(kind: .remoteService, detail: "x").persistedValue, updatedAt: Date())))
        seed("library", revisions: [1], state: .failed, kind: .remoteService)
        let summary = try XCTUnwrap(store.summary())
        XCTAssertEqual(summary.relaunchRetries, 1, "only the photo library row runs again at the next launch")
        XCTAssertEqual(summary.finalParked, 1, "the folder file")

        let folderOnly = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("folder.sqlite")))
        defer { folderOnly.close() }
        XCTAssertTrue(
            folderOnly.upsert(
                .init(
                    source: .init(kind: .fileURL, identifier: "/folder/a.jpg"), revision: .init(rawValue: 1),
                    originalFilename: "a.jpg", state: .failed,
                    lastError: BackupIssueRecord(kind: .remoteService, detail: "x").persistedValue, updatedAt: Date())))
        XCTAssertTrue(
            folderOnly.upsert(
                .init(
                    source: .init(kind: .fileURL, identifier: "/folder/b.jpg"), revision: .init(rawValue: 1),
                    originalFilename: "b.jpg", state: .completed, updatedAt: Date())))
        let status = BackupStatus(
            progress: BackupSyncProgress(summary: try XCTUnwrap(folderOnly.summary())), isScanning: false)
        XCTAssertEqual(status.phase, .completed)
        XCTAssertEqual(status.titleKey, "backup.phase_completed_with_omissions")
        XCTAssertEqual(status.listedParked, 1, "the folder row's calm line counts the file")

        // A missing file still leaves a gap.
        var gone = status
        gone.listedParked = 0
        gone.sourceMissing = 1
        XCTAssertEqual(gone.titleKey, "backup.phase_completed_with_omissions")

        // A folder that asks the person counts the final file in its one detail line, not in a second one.
        let unreadable = status.afterFolderEnumerationFailure()
        XCTAssertEqual(unreadable.phase, .needsAttention)
        XCTAssertEqual(unreadable.localizedDetail, L10n.string("backup.detail_attention \(1)"))
    }

    /// #1706: an older failed revision of a photo whose edit is backed up keeps nothing waiting.
    func testAnOlderFailedRevisionOfABackedUpEditKeepsNothingWaiting() throws {
        seed("edited", revisions: [1], state: .failed, kind: .remoteService)
        seed("edited", revisions: [2], state: .completed, kind: nil)
        let summary = try XCTUnwrap(store.summary())
        XCTAssertEqual(summary.failed, 1, "the row stays in the queue")
        XCTAssertEqual(summary.relaunchRetries, 0)
        XCTAssertEqual(summary.attention + summary.listedParked + summary.finalParked, 0)
        let status = BackupStatus(progress: BackupSyncProgress(summary: summary), isScanning: false)
        XCTAssertEqual(status.phase, .completed)
        XCTAssertEqual(try XCTUnwrap(store.photoGroupCounts()).backedUp, 1)
    }

    /// #1715: while the app runs, failed rows that run again by themselves get a wake once per interval when nothing
    /// else is due, so a waiting status is true; each such run leaves them one attempt.
    func testFailedRowsRunAgainOncePerIntervalWithOneAttempt() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let interval = BackupAutomaticRetryPlanner.failedRowRetryInterval
        XCTAssertEqual(interval, 6 * 3600)
        XCTAssertEqual(
            BackupAutomaticRetryPlanner.nextFailedRowRetry(relaunchRetries: 1, lastRun: now, jitter: 0),
            now.addingTimeInterval(interval * 0.9))
        XCTAssertEqual(
            BackupAutomaticRetryPlanner.nextFailedRowRetry(relaunchRetries: 3, lastRun: now, jitter: 1),
            now.addingTimeInterval(interval))
        XCTAssertNil(
            BackupAutomaticRetryPlanner.nextFailedRowRetry(relaunchRetries: 0, lastRun: now, jitter: 0),
            "nothing runs again by itself")
        // Work that waits for hours never postpones the failed rows, and the wake is never later than the work's.
        let failedRows = now.addingTimeInterval(interval)
        XCTAssertEqual(
            BackupAutomaticRetryPlanner.earliestWake(
                dueWork: now.addingTimeInterval(2 * interval), failedRows: failedRows),
            failedRows)
        XCTAssertEqual(
            BackupAutomaticRetryPlanner.earliestWake(dueWork: now.addingTimeInterval(60), failedRows: failedRows),
            now.addingTimeInterval(60))
        XCTAssertEqual(
            BackupAutomaticRetryPlanner.earliestWake(dueWork: now.addingTimeInterval(60), failedRows: nil),
            now.addingTimeInterval(60))
        XCTAssertEqual(BackupAutomaticRetryPlanner.automaticRequeueAttempts(BackupRetryPolicy(maxAttempts: 8)), 7)
        // Any pass start after the interval runs them again, so a busy app does not postpone them.
        XCTAssertTrue(BackupAutomaticRetryPlanner.runsFailedRowsAgain(lastRun: nil, now: now), "the first pass")
        XCTAssertFalse(
            BackupAutomaticRetryPlanner.runsFailedRowsAgain(lastRun: now, now: now.addingTimeInterval(3_600)))
        XCTAssertTrue(
            BackupAutomaticRetryPlanner.runsFailedRowsAgain(lastRun: now, now: now.addingTimeInterval(interval)))
    }

    func testAnEmptyQueueCountsNoPhoto() throws {
        XCTAssertEqual(try XCTUnwrap(store.photoGroupCounts()), BackupPhotoGroupCounts())
    }

    /// A read that cannot finish gives no count: the status then shows no number rather than a partial one.
    func testAFailedReadGivesNoCount() throws {
        seed("photo", revisions: [1], state: .completed, kind: nil)
        let fault = try SQLiteReadInterrupt(in: store!, matching: "SELECT source_kind, source_id, revision_us, state")
        defer { fault.stop() }
        XCTAssertNil(store.photoGroupCounts())
        XCTAssertTrue(fault.fired)
    }

    // MARK: - The problem list

    func testTheProblemListShowsEachPhotoOnceIncludingMissingPhotos() throws {
        seed("deleted", revisions: [1, 2, 3], state: .failedPermanent, kind: .deletedElsewhere)
        seed("final", revisions: [4, 5], state: .failedPermanent, kind: .remoteDraftStale)
        seed("missing", revisions: [1, 2], state: .sourceMissing, kind: .sourceMissing)
        seed("unsupported", revisions: [1], state: .failedPermanent, kind: .unsupported)
        seed("unsupported-retry", revisions: [1], state: .failed, kind: .unsupported)
        seed("decided", revisions: [1], state: .failedPermanent, kind: .remoteDraftStale)
        seed("decided", revisions: [2], state: .failedPermanent, kind: .deletedElsewhere)
        seed("edited", revisions: [1], state: .failedPermanent, kind: .deletedElsewhere)
        seed("edited", revisions: [2], state: .failedPermanent, kind: .remoteDraftStale)

        let snapshot = try XCTUnwrap(BackupProblemSnapshot.listed(in: store))
        XCTAssertEqual(
            snapshot.rows.map(\.item.filename).sorted(),
            [
                "decided.heic", "deleted.heic", "edited.heic", "final.heic",
                "missing.heic", "unsupported-retry.heic", "unsupported.heic",
            ])
        XCTAssertEqual(
            snapshot.rows.first { $0.item.filename == "edited.heic" }?.item.issue, .remoteDraftStale,
            "the newest revision stands for the photo; its older decision is no second row")
        XCTAssertEqual(snapshot.decisionCount, 2, "the bottom bar counts photos")
        XCTAssertEqual(snapshot.counts, [.notAvailable: 3, .other: 2, .deletedInProton: 2])
        let unavailable = try snapshot.causes.filter { $0.reason == .notAvailable }.flatMap {
            try XCTUnwrap(snapshot.rows($0, range: 0..<snapshot.count($0)))
        }
        XCTAssertEqual(
            unavailable.map(\.item.filename), ["missing.heic", "unsupported.heic", "unsupported-retry.heic"])
        XCTAssertTrue(unavailable.allSatisfy { !$0.item.isDismissable })
        XCTAssertEqual(
            snapshot.rows.first { $0.item.filename == "decided.heic" }?.item.issue, .deletedElsewhere,
            "a photo whose newest revision is a decision gets no second row for its older final revision")
        let final = try XCTUnwrap(snapshot.rows.first { $0.item.filename == "final.heic" }?.item)
        XCTAssertEqual(final.revision, UploadBackupRevision(rawValue: 5), "the newest revision stands for the photo")
        let key = try XCTUnwrap(snapshot.rows.first { $0.item == final }?.key)
        XCTAssertEqual(snapshot.targets(.hide, selected: [key])?.changeNotices(0..<1, hide: true), 1)
        for revision in [4, 5] {
            XCTAssertEqual(
                try store.entry(for: XCTUnwrap(final.source), revision: .init(rawValue: Int64(revision)))?.state,
                .dismissedFailure)
        }
        XCTAssertEqual(final.section, .notPossible)
        let deleted = try XCTUnwrap(snapshot.rows.first { $0.item.filename == "deleted.heic" }?.item)
        XCTAssertEqual(deleted.section, .deletedInProton, "a calm choice, not an action")
    }

    // MARK: - A copy at Proton that never became final

    /// #1733: a photo on this device whose copy at Proton never became final is a calm group of its own: the card does
    /// not say that everything is backed up, shows no warning, and names the photo in an info line that opens the list;
    /// the list shows it with its reason. A photo that left the device has its own reason.
    func testAnIncompleteCopyInProtonIsACalmGroupOfItsOwn() throws {
        let marker = BackupIssueRecord(
            kind: .remoteService, detail: "not final",
            remoteCopyWait: .init(since: Date(timeIntervalSince1970: 0), waits: 20), remoteCopyUnavailable: true)
        func group(_ state: UploadBackupSyncQueueState, _ record: BackupIssueRecord = marker) -> BackupPhotoGroup {
            BackupPhotoGroup.of(state: state, record: record, sourceKind: .photoLibraryAsset)
        }
        XCTAssertEqual(group(.failed), .incompleteInProton)
        XCTAssertEqual(group(.discovered), .incompleteInProton, "a check by Back Up Now keeps nothing waiting")
        XCTAssertEqual(group(.completed), .backedUp)
        XCTAssertEqual(group(.sourceMissing), .notAvailable, "a photo that left the device")
        var left = marker
        left.kind = .sourceMissing
        XCTAssertEqual(group(.discovered, left), .notAvailable)

        seed("incomplete", record: marker)
        var gone = marker
        gone.kind = .sourceMissing
        seed("gone", state: .sourceMissing, record: gone)
        seed("safe", revisions: [1], state: .completed, kind: nil)

        let counts = try XCTUnwrap(store.photoGroupCounts())
        XCTAssertEqual(counts.incompleteInProton, 1)
        XCTAssertEqual(counts.notAvailable, 1, "only the photo that left the device")
        XCTAssertEqual(counts.backedUp, 1)
        XCTAssertEqual(counts.excluded, 2)
        let summary = try XCTUnwrap(store.summary())
        XCTAssertEqual(summary.attention, 0, "no warning: the person cannot fix it")
        XCTAssertEqual(summary.relaunchRetries, 0, "no automatic run checks it again")
        XCTAssertEqual(summary.listedParked, 1, "the list shows it")
        var status = BackupStatus(progress: BackupSyncProgress(summary: summary), isScanning: false)
        status.photoGroups = counts
        XCTAssertEqual(status.phase, .completed)
        XCTAssertEqual(status.needsAttentionCount, 0)

        let display = BackupStatusPresentation(status)
        XCTAssertNotEqual(display.headlineKey, "backup.phase_completed", "no all-clear while a photo is not backed up")
        XCTAssertEqual(display.localizedHeadline, L10n.string("backup.phase_completed_with_omissions"))
        XCTAssertEqual(display.accessory, .notice, "no success shield")
        XCTAssertNil(display.localizedReviewAction)
        XCTAssertEqual(display.localizedSubtitle, L10n.string("backup.detail_photos \(1)"))
        XCTAssertEqual(display.infoLines.map(\.group), [.notAvailable, .incompleteInProton])
        let line = try XCTUnwrap(display.infoLines.last)
        XCTAssertEqual(line.text, L10n.string("backup.info_incomplete_in_proton \(1)"))

        let snapshot = try XCTUnwrap(BackupProblemSnapshot.listed(in: store))
        XCTAssertEqual(snapshot.rows.map(\.item.filename), ["incomplete.heic", "gone.heic"])
        let row = try XCTUnwrap(snapshot.rows.first?.item)
        XCTAssertEqual(row.section, .incompleteInProton)
        XCTAssertEqual(row.reason, L10n.string("backup.issue_incomplete_in_proton"))
        XCTAssertEqual(row.section.localizedTitle, L10n.string("backup.section_incomplete_in_proton"))
        XCTAssertFalse(row.showsWarningColor, "a calm row: the person cannot fix the cause")
        XCTAssertTrue(
            BackupFailedItem(
                entry: .init(
                    source: .init(kind: .photoLibraryAsset, identifier: "other"), revision: .init(rawValue: 1),
                    originalFilename: "other.heic", state: .failed,
                    lastError: BackupIssueRecord(kind: .remoteService, detail: "x").persistedValue, updatedAt: Date())
            ).showsWarningColor, "other rows keep their color")
        XCTAssertFalse(BackupItemOutcome(state: .failed, record: marker).raisesAttention)
    }

    // MARK: - Helpers

    /// #1811: a photo that ended deleted in Proton (the check, or Keep Deleted) is in the group of a photo that waits for
    /// the question, on the counts, the problem list and the info of the status. Only the newest revision counts.
    func testAPhotoThatEndedDeletedInProtonJoinsTheGroupOnEverySurface() throws {
        seed("kept", revisions: [1, 2], state: .skippedRemoteDeletion, kind: .remoteDeletion)
        seed("asked", revisions: [1], state: .failedPermanent, kind: .deletedElsewhere)
        seed("restored", revisions: [1], state: .skippedRemoteDeletion, kind: .remoteDeletion)
        seed("restored", revisions: [2], state: .completed, kind: nil)
        seed("stopped", revisions: [1], state: .skippedRemoteDeletion, kind: .remoteDeletion)
        seed("stopped", revisions: [2], state: .failedPermanent, kind: .remoteDraftStale)

        let counts = try XCTUnwrap(store.photoGroupCounts())
        XCTAssertEqual(counts.deletedInProton, 2, "kept and asked")
        XCTAssertEqual(counts.other, 1, "stopped: its newest revision is a final failure")
        XCTAssertEqual(counts.backedUp, 1, "restored: its newest revision is backed up")

        let snapshot = try XCTUnwrap(BackupProblemSnapshot.listed(in: store))
        XCTAssertEqual(snapshot.rows.map(\.item.filename).sorted(), ["asked.heic", "kept.heic", "stopped.heic"])
        let kept = try XCTUnwrap(snapshot.rows.first { $0.item.filename == "kept.heic" }?.item)
        XCTAssertEqual(kept.section, .deletedInProton)
        XCTAssertEqual(kept.revision, UploadBackupRevision(rawValue: 2), "the newest revision stands for the photo")
        XCTAssertEqual(kept.reason, L10n.string("backup.state_skipped_remote_deletion"))
        XCTAssertTrue(kept.offersBackUpAgain)
        XCTAssertFalse(kept.offersKeepDeleted, "nothing is left to keep")
        XCTAssertFalse(kept.isDismissable)
        XCTAssertFalse(kept.showsWarningColor, "a calm row")
        XCTAssertEqual(snapshot.decisionCount, 1, "the bottom bar acts only on the photo that waits for the question")

        var status = BackupStatus(
            progress: BackupSyncProgress(summary: try XCTUnwrap(store.summary())), isScanning: false)
        status.photoGroups = counts
        XCTAssertEqual(counts.keptDeleted, 1)
        XCTAssertTrue(status.leftFilesOut)
        var keptOnly = BackupPhotoGroupCounts()
        keptOnly.deletedInProton = 1
        keptOnly.keptDeleted = 1
        var resolved = status
        resolved.photoGroups = keptOnly
        XCTAssertEqual(BackupStatusPresentation(resolved).accessory, .success)
        let line = try XCTUnwrap(BackupStatusPresentation(status).infoLines.first { $0.group == .deletedInProton })
        XCTAssertEqual(line.text, L10n.string("backup.info_deleted_in_proton \(2)"))
    }

    private func seed(
        _ name: String, state: UploadBackupSyncQueueState = .failed, record: BackupIssueRecord
    ) {
        XCTAssertTrue(
            store.upsert(
                .init(
                    source: .init(kind: .photoLibraryAsset, identifier: name), revision: .init(rawValue: 1),
                    originalFilename: "\(name).heic", state: state, lastError: record.persistedValue,
                    updatedAt: Date())))
    }

    private func seed(
        _ name: String, revisions: [Int64], state: UploadBackupSyncQueueState, kind: BackupIssueKind?,
        resource: UploadSourceIdentity.Resource = .primary
    ) {
        for revision in revisions {
            XCTAssertTrue(
                store.upsert(
                    .init(
                        source: .init(kind: .photoLibraryAsset, identifier: name, resource: resource),
                        revision: .init(rawValue: revision), originalFilename: "\(name).heic", state: state,
                        lastError: kind.map { BackupIssueRecord(kind: $0, detail: "\(name)").persistedValue },
                        updatedAt: Date())))
        }
    }
}
