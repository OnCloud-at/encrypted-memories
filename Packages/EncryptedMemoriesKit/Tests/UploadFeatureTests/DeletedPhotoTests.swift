import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import UploadCore

final class DeletedPhotoTests: XCTestCase {
    private var directory: URL!
    private var journal: EditReplacementJournalFileStore!
    private let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "deleted-photo")
    private let date = Date(timeIntervalSince1970: 1_720_000_001)
    private let digest = Data(repeating: 1, count: 20)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
    }

    override func tearDownWithError() throws {
        journal = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func descriptor(
        source: UploadSourceIdentity? = nil, revision: UploadBackupRevision? = nil
    ) -> UploadResourceDescriptor {
        UploadResourceDescriptor(
            source: source ?? self.source, fileURL: directory.appendingPathComponent("photo.heic"),
            filename: "photo.heic", fileSize: 20, modificationDate: date,
            precomputedSHA1Digest: digest, backupRevision: revision)
    }

    private var contentHash: String { "ch(\(UploadContentSHA1.hexString(digest: digest)))" }

    private func pipeline(_ checker: FakeChecker = FakeChecker()) -> UploadDedupePipeline {
        UploadDedupePipeline(store: FakeIdentityStore(), checker: checker, replacementJournal: journal)
    }

    private func addEarlierUpload() throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "gone"), for: source)
    }

    func testPositiveDeletionOutsideScopeSkipsWithoutQuestion() async throws {
        try addEarlierUpload()
        let checker = FakeChecker()
        checker.remoteItemsByNameHash["nh(photo.heic)"] = [
            .init(nameHash: "nh(photo.heic)", contentHash: contentHash, linkState: .trashed, linkID: "other")
        ]
        let result = try await pipeline(checker).resolve(descriptor())
        XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "other"))
        XCTAssertEqual(checker.contentFindCallCount, 0)
        XCTAssertNil(journal.entry(for: source).deletionCheckStartedAt)
    }

    func testBackUpAgainOfAKnownTrashedDuplicateRequiresEmptyTrashAndExactConsent() async throws {
        let checker = FakeChecker()
        let pipeline = pipeline(checker)
        let revision = UploadBackupRevision(rawValue: 7)
        let resource = descriptor(revision: revision)
        checker.remoteItemsByNameHash["nh(photo.heic)"] = [
            .init(nameHash: "nh(photo.heic)", contentHash: contentHash, linkState: .trashed, linkID: "trash")
        ]
        let first = try await pipeline.resolve(resource)
        XCTAssertEqual(first.decision, .skip(.trashedDuplicate, remoteLinkID: "trash"))

        try journal.backUpAgain(revision: revision, for: source)
        let stillTrashed = try await pipeline.resolve(resource)
        XCTAssertEqual(stillTrashed.decision, .skip(.trashedDuplicate, remoteLinkID: "trash"))

        checker.remoteItemsByNameHash.removeAll()
        checker.deletionMetadata = UploadLinkStateSnapshot(states: [:], complete: true)
        let differentRevision = try await pipeline.resolve(descriptor(revision: .init(rawValue: 8)))
        XCTAssertEqual(differentRevision.decision, .skip(.deletedRemotely, remoteLinkID: "trash"))
        if differentRevision.decision == .upload {
            await pipeline.uploadDidFail(descriptor(revision: .init(rawValue: 8)))
        }
        checker.deletionMetadata = UploadLinkStateSnapshot(states: ["trash": 2], complete: true)
        let omittedTrash = try await pipeline.resolve(resource)
        XCTAssertEqual(omittedTrash.decision, .skip(.trashedDuplicate, remoteLinkID: "trash"))
        if omittedTrash.decision == .upload { await pipeline.uploadDidFail(resource) }

        checker.deletionMetadata = UploadLinkStateSnapshot(states: [:], complete: false)
        let uncertain = try await pipeline.resolve(resource)
        XCTAssertNotEqual(uncertain.decision, .upload)
        if uncertain.decision == .upload { await pipeline.uploadDidFail(resource) }

        checker.deletionMetadata = UploadLinkStateSnapshot(states: [:], complete: true)
        let consented = try await pipeline.resolve(resource)
        XCTAssertEqual(consented.decision, .upload)
        await pipeline.uploadDidFail(resource)
    }

    func testContentUnderAnotherNameProvesLiveEvenAfterKeepDeleted() async throws {
        try addEarlierUpload()
        try journal.recordKeptDeletionForFixture(for: source)
        let checker = FakeChecker()
        checker.remoteItemsByContentHash[contentHash] = .init(
            nameHash: "nh(renamed.heic)", contentHash: contentHash, linkState: .active, linkID: "live")
        let result = try await pipeline(checker).resolve(descriptor())
        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "live"))
    }

    func testKeepDeletedSurvivesLossOfTheRemoteHistory() async throws {
        try journal.recordKeptDeletionForFixture(for: source)
        let result = try await pipeline().resolve(descriptor(revision: .init(rawValue: 7)))
        XCTAssertEqual(result.decision, .skip(.deletedRemotely, remoteLinkID: nil))
    }

    func testNeverBackedUpAndWatchedFolderStillUpload() async throws {
        let fresh = try await pipeline().resolve(descriptor())
        XCTAssertEqual(fresh.decision, .upload)
        try addEarlierUpload()
        let file = UploadSourceIdentity(kind: .fileURL, identifier: "fixture-file")
        let folder = try await pipeline().resolve(descriptor(source: file))
        XCTAssertEqual(folder.decision, .upload)
    }

    func testKeepDeletedAndRevisionConsentDoNotDependOnAnEditFlag() async throws {
        try addEarlierUpload()
        let unedited = try await pipeline().resolve(descriptor())
        XCTAssertEqual(unedited.decision, .awaitDeletionCheck)
        try journal.recordKeptDeletionForFixture(for: source)
        let kept = try await pipeline().resolve(descriptor())
        XCTAssertEqual(kept.decision, .skip(.deletedRemotely, remoteLinkID: "gone"))
        try journal.backUpAgain(revision: .init(rawValue: 7), for: source)
        let older = try await pipeline().resolve(descriptor(revision: .init(rawValue: 6)))
        XCTAssertEqual(older.decision, .awaitDeletionCheck)
        let same = try await pipeline().resolve(descriptor(revision: .init(rawValue: 7)))
        XCTAssertEqual(same.decision, .upload)
        // Consent covers only the version the person saw.
        let newer = try await pipeline().resolve(descriptor(revision: .init(rawValue: 8)))
        XCTAssertEqual(newer.decision, .awaitDeletionCheck)
    }

    func testCurrentOrRetiredMainRestoreClearsAllDeletionState() async throws {
        for retired in [false, true] {
            try addEarlierUpload()
            if retired { try journal.settle(["gone"], related: [], trashed: true, for: source) }
            try journal.backUpAgain(revision: .init(rawValue: 7), for: source)
            try journal.startDeletionCheck(at: date, for: source)
            let checker = FakeChecker()
            checker.linkVisibilityByID["gone"] = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil)
            let result = try await pipeline(checker).resolve(descriptor())
            XCTAssertEqual(result.decision, .upload)
            let entry = journal.entry(for: source)
            XCTAssertNil(entry.keptDeleted)
            XCTAssertNil(entry.backUpAgainRevision)
            XCTAssertNil(entry.deletionCheckStartedAt)
        }
    }

    func testMatchingRetiredRestoreClearsChoiceBeforeItIsAdopted() async throws {
        for keep in [true, false] {
            try addEarlierUpload()
            try journal.settle(["gone"], related: [], trashed: true, for: source)
            if keep {
                try journal.recordKeptDeletionForFixture(for: source)
            } else {
                try journal.backUpAgain(revision: .init(rawValue: 7), for: source)
            }
            try journal.startDeletionCheck(at: date, for: source)
            let checker = FakeChecker()
            checker.remoteItemsByNameHash["nh(photo.heic)"] = [
                .init(nameHash: "nh(photo.heic)", contentHash: contentHash, linkState: .active, linkID: "gone")
            ]
            let restored = try await pipeline(checker).resolve(descriptor())
            XCTAssertEqual(restored.decision, .skip(.activeDuplicate, remoteLinkID: "gone"))
            XCTAssertNil(journal.entry(for: source).keptDeleted)
            XCTAssertNil(journal.entry(for: source).backUpAgainRevision)
            XCTAssertNil(journal.entry(for: source).deletionCheckStartedAt)
        }
    }

    func testJournalRoundTripAndLedgerOnlyEntriesPersist() throws {
        let entry = EditReplacementJournalEntry(
            keptDeleted: true, backUpAgainRevision: .init(rawValue: 7), deletionCheckStartedAt: date)
        XCTAssertEqual(
            try JSONDecoder().decode(
                EditReplacementJournalEntry.self,
                from: JSONEncoder().encode(entry)), entry)
        XCTAssertFalse(EditReplacementJournalEntry(keptDeleted: true).isEmpty)
        XCTAssertFalse(EditReplacementJournalEntry(backUpAgainRevision: .init(rawValue: 7)).isEmpty)
        XCTAssertFalse(EditReplacementJournalEntry(deletionCheckStartedAt: date).isEmpty)
        try journal.recordKeptDeletionForFixture(for: source)
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertTrue(journal.entry(for: source).keptDeleted == true)
        try journal.backUpAgain(revision: .init(rawValue: 7), for: source)
        try journal.startDeletionCheck(at: date, for: source)
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(journal.entry(for: source).backUpAgainRevision, .init(rawValue: 7))
        XCTAssertEqual(journal.entry(for: source).deletionCheckStartedAt, date)
        // The runner clears the choice on every successful backup path, series included.
        try journal.clearDeletionChoice(for: source)
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertNil(journal.entry(for: source).backUpAgainRevision)
        XCTAssertNil(journal.entry(for: source).deletionCheckStartedAt)
        XCTAssertNil(journal.entry(for: source).keptDeleted)
    }

    func testIssueDecodeKeepsFutureDetailAndRecognizesDeletedElsewhere() throws {
        let future = #"{"kind":"futureDeletionKind","detail":"A future reason","automaticRetryAttempt":2}"#
        let persisted = BackupIssueRecord.storagePrefix + Data(future.utf8).base64EncodedString()
        let decoded = try XCTUnwrap(BackupIssueRecord.decode(persisted))
        XCTAssertEqual(decoded.kind, .unknown)
        XCTAssertEqual(decoded.detail, "A future reason")
        XCTAssertEqual(decoded.automaticRetryAttempt, 2)
        let knownValue =
            "encryptedmemories-backup-issue-v1:"
            + "eyJraW5kIjoiZGVsZXRlZEVsc2V3aGVyZSIsImRldGFpbCI6IlJlbW92ZWQiLCJhdXRvbWF0aWNSZXRyeUF0dGVtcHQiOjB9"
        XCTAssertEqual(BackupIssueRecord.decode(knownValue)?.kind, .deletedElsewhere)
        XCTAssertFalse(BackupItemOutcome(issue: .deletedElsewhere).isRetryable)
    }

    func testRunnerDefersWithoutSuccessThenParksAndInvalidatesOncePerPass() async throws {
        let clock = BackupTestClock(start: date)
        let trail = SupportEventTrail()
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent("queue"), supportTrail: trail))
        let states = try XCTUnwrap(UploadBackupStateManifestStore(url: directory.appendingPathComponent("states")))
        defer { states.close() }
        let checker = FakeChecker()
        let identities = FakeIdentityStore()
        let pipeline = UploadDedupePipeline(
            store: identities, hasher: FakeHasher(), checker: checker, replacementJournal: journal)
        let uploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
        let replacement = EditedPhotoReplacement(
            remote: FakeEditReplacementRemote(), albums: FakeAlbumCarryOver(), relations: checker,
            identities: identities, journal: journal)
        let runner = BackupSyncRunner(
            queue: queue, preflight: UploadBackupPreflightIndex(store: states),
            resolver: ScriptedBackupResolver(defaultModified: date), identityResolver: pipeline,
            uploader: uploader, editReplacement: replacement,
            configuration: .init(throttle: .init(baseConcurrency: 1)), clock: clock, now: { clock.now })
        let revision = UploadBackupRevision(date: date)
        for id in ["deleted-photo", "deleted-photo-2"] {
            let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: id)
            try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "gone-\(id)"), for: source)
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: source, revision: revision,
                        originalFilename: "\(id).heic", state: .discovered, updatedAt: date)))
        }
        // Queue age cannot count as a deletion check. The first read still defers an hour-old row.
        clock.advance(by: 3_600)
        let firstCheck = clock.now
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(checker.invalidateCallCount, 1)
        let deferred = try XCTUnwrap(queue.entry(for: source, revision: revision))
        XCTAssertEqual(deferred.state, .discovered)
        XCTAssertEqual(deferred.attempts, 0)
        XCTAssertEqual(deferred.updatedAt, firstCheck.addingTimeInterval(120))
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertNil(states.record(for: source, revision: revision))
        XCTAssertEqual(
            trail.export(hashingWith: SupportReportIdentifierHasher()).events.filter {
                $0.kind == .backupRowWaiting
            }.count, 2)
        clock.advance(by: 120)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.updatedAt, firstCheck.addingTimeInterval(600))
        clock.advance(by: 479)
        _ = queue.makeRetryableWorkEligible(updatedAt: clock.now)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.updatedAt, firstCheck.addingTimeInterval(659))
        clock.advance(by: 60)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        let parked = try XCTUnwrap(queue.entry(for: source, revision: revision))
        XCTAssertEqual(parked.state, .failedPermanent)
        XCTAssertEqual(parked.attempts, 0)
        XCTAssertEqual(BackupIssueRecord.decode(parked.lastError)?.kind, .deletedElsewhere)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertNil(states.record(for: source, revision: revision))
        _ = queue.makeRetryableWorkEligible(updatedAt: clock.now)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .failedPermanent)
        XCTAssertEqual(
            trail.export(hashingWith: SupportReportIdentifierHasher()).events.filter {
                $0.kind == .backupRowParked && $0.reason == .deletedElsewhere
            }.count, 2)
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        await projector.start(generation: generation, context: .init()) { _ in }
        let projected = await projector.projectNow(context: .init(), generation: generation, revision: 1)
        // A deletion decision is a calm choice, never a warning (#1706): the backup is finished and the info offers it.
        XCTAssertEqual(projected?.status.phase, .completed)
        XCTAssertEqual(projected?.status.backedUp, 0)
        XCTAssertEqual(projected?.status.needsAttentionCount, 0)
        XCTAssertEqual(projected?.status.listedParked, 2)
        let display = try XCTUnwrap(projected.map { BackupStatusPresentation($0.status) })
        XCTAssertEqual(display.attentionCount, 0)
        XCTAssertEqual(display.infoLines.map(\.group), [.deletedInProton])
        await projector.stop()
        let support = queue.backupSupportSnapshot()
        XCTAssertEqual(support.parkedByReason.first { $0.reason == .deletedElsewhere }?.count, 2)
        queue.close()
    }

    func testNinetySecondRemoteLagSettlesOnTheNextEligibleCheck() async throws {
        let clock = BackupTestClock(start: date)
        let queue = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("queue")))
        let states = try XCTUnwrap(UploadBackupStateManifestStore(url: directory.appendingPathComponent("states")))
        defer {
            queue.close()
            states.close()
        }
        let checker = FakeChecker()
        let identities = FakeIdentityStore()
        let pipeline = UploadDedupePipeline(
            store: identities, hasher: FakeHasher(), checker: checker, replacementJournal: journal)
        let uploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
        let resolver = ScriptedBackupResolver(defaultModified: date)
        resolver.setEditRevision(.revision(UploadBackupRevision(date: date)), for: source.identifier)
        let replacement = EditedPhotoReplacement(
            remote: FakeEditReplacementRemote(), albums: FakeAlbumCarryOver(), relations: checker,
            identities: identities, journal: journal)
        let runner = BackupSyncRunner(
            queue: queue, preflight: UploadBackupPreflightIndex(store: states), resolver: resolver,
            identityResolver: pipeline, uploader: uploader, editReplacement: replacement,
            clock: clock, now: { clock.now })
        let revision = UploadBackupRevision(date: date)
        try addEarlierUpload()
        XCTAssertTrue(
            queue.upsert(
                .init(
                    source: source, revision: revision,
                    originalFilename: "photo.heic", state: .discovered, updatedAt: date)))
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .discovered)
        let identity = try XCTUnwrap(identities.record(for: source))
        clock.advance(by: 90)
        checker.remoteItemsByNameHash[identity.nameHash] = [
            .init(nameHash: identity.nameHash, contentHash: identity.contentHash, linkState: .active, linkID: "visible")
        ]
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .discovered)
        XCTAssertTrue(uploader.requests.isEmpty)
        clock.advance(by: 30)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .alreadyBackedUp)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertNil(journal.entry(for: source).deletionCheckStartedAt)
    }

    func testBackUpAgainUploadsOnceClearsConsentAndLaterDeletionWaits() async throws {
        let clock = BackupTestClock(start: date)
        let queue = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("queue")))
        let states = try XCTUnwrap(UploadBackupStateManifestStore(url: directory.appendingPathComponent("states")))
        defer {
            queue.close()
            states.close()
        }
        let checker = FakeChecker()
        let identities = FakeIdentityStore()
        let hasher = FakeHasher()
        let pipeline = UploadDedupePipeline(
            store: identities, hasher: hasher, checker: checker, replacementJournal: journal)
        let uploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
        let resolver = ScriptedBackupResolver(defaultModified: date)
        resolver.setEditRevision(.revision(UploadBackupRevision(date: date)), for: source.identifier)
        let replacement = EditedPhotoReplacement(
            remote: FakeEditReplacementRemote(), albums: FakeAlbumCarryOver(), relations: checker,
            identities: identities, journal: journal)
        let runner = BackupSyncRunner(
            queue: queue, preflight: UploadBackupPreflightIndex(store: states), resolver: resolver,
            identityResolver: pipeline, uploader: uploader, editReplacement: replacement,
            configuration: .init(throttle: .init(baseConcurrency: 1)), clock: clock, now: { clock.now })
        let revision = UploadBackupRevision(date: date)
        try addEarlierUpload()
        try journal.backUpAgain(revision: revision, for: source)
        XCTAssertTrue(
            queue.upsert(
                .init(
                    source: source, revision: revision,
                    originalFilename: "photo.heic", state: .discovered, updatedAt: date)))
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(uploader.requests.count, 1)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .completed)
        XCTAssertNil(journal.entry(for: source).backUpAgainRevision)
        XCTAssertNil(journal.entry(for: source).deletionCheckStartedAt)
        let nextDate = date.addingTimeInterval(1)
        resolver.setModified(nextDate, for: source.identifier)
        let nextRevision = UploadBackupRevision(date: nextDate)
        let lastLink = try XCTUnwrap(identities.record(for: source)?.remoteLinkID)
        checker.remoteItemsByContentHash.removeAll()
        checker.linkVisibilityByID[lastLink] = RemoteLinkVisibility(isActive: false, mainPhotoLinkID: nil)
        hasher.contentSeeds[URL(fileURLWithPath: source.identifier).path] = "new-bytes-after-deletion"
        XCTAssertTrue(
            queue.upsert(
                .init(
                    source: source, revision: nextRevision,
                    originalFilename: "next.heic", state: .discovered, updatedAt: date)))
        _ = await runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try queue.entry(for: source, revision: nextRevision)?.state, .discovered)
        XCTAssertEqual(uploader.requests.count, 1)
        XCTAssertNil(journal.entry(for: source).backUpAgainRevision)
    }

    private struct RunnerParts {
        let queue: UploadBackupSyncQueueManifestStore
        let states: UploadBackupStateManifestStore
        let resolver: ScriptedBackupResolver
        let uploader: MockUploader
        let runner: BackupSyncRunner
    }

    /// A runner over stores in the test directory, so a second runner can continue with the same queue.
    private func makeRunner(
        journal: EditReplacementJournalFileStore, identities: FakeIdentityStore, checker: FakeChecker
    ) throws -> RunnerParts {
        let clock = BackupTestClock(start: date)
        let queue = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("queue")))
        let states = try XCTUnwrap(UploadBackupStateManifestStore(url: directory.appendingPathComponent("states")))
        let pipeline = UploadDedupePipeline(
            store: identities, hasher: FakeHasher(), checker: checker, replacementJournal: journal)
        let uploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
        let resolver = ScriptedBackupResolver(defaultModified: date)
        resolver.setEditRevision(.revision(UploadBackupRevision(date: date)), for: source.identifier)
        let replacement = EditedPhotoReplacement(
            remote: FakeEditReplacementRemote(), albums: FakeAlbumCarryOver(), relations: checker,
            identities: identities, journal: journal)
        let runner = BackupSyncRunner(
            queue: queue, preflight: UploadBackupPreflightIndex(store: states), resolver: resolver,
            identityResolver: pipeline, uploader: uploader, editReplacement: replacement,
            configuration: .init(throttle: .init(baseConcurrency: 1)), clock: clock, now: { clock.now })
        return RunnerParts(queue: queue, states: states, resolver: resolver, uploader: uploader, runner: runner)
    }

    func testAConsentCoversOnlyItsOwnRevision() async throws {
        try addEarlierUpload()
        let consented = UploadBackupRevision(date: date)
        // A consent that a failed write left behind after its backup.
        try journal.backUpAgain(revision: consented, for: source)
        let later = date.addingTimeInterval(30)
        let result = try await pipeline().resolve(
            UploadResourceDescriptor(
                source: source, fileURL: directory.appendingPathComponent("photo.heic"), filename: "photo.heic",
                fileSize: 20, modificationDate: later, precomputedSHA1Digest: digest,
                backupRevision: UploadBackupRevision(date: later)))
        XCTAssertEqual(result.decision, .awaitDeletionCheck, "a later deleted version asks again")
        let same = try await pipeline().resolve(descriptor(revision: consented))
        XCTAssertEqual(same.decision, .upload, "the consented version uploads")
    }

    func testABackupOfANewerRevisionSettlesItsParkedRow() async throws {
        let parts = try makeRunner(journal: journal, identities: FakeIdentityStore(), checker: FakeChecker())
        defer {
            parts.queue.close()
            parts.states.close()
        }
        let queued = UploadBackupRevision(date: date)
        let current = UploadBackupRevision(date: date.addingTimeInterval(60))
        XCTAssertTrue(
            parts.queue.upsert(
                .init(
                    source: source, revision: current, originalFilename: "photo.heic", state: .discovered,
                    updatedAt: date)))
        XCTAssertTrue(
            parts.queue.updateState(
                source: source, revision: current, state: .failedPermanent, attempts: nil,
                lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                updatedAt: date))
        XCTAssertTrue(
            parts.queue.upsert(
                .init(
                    source: source, revision: queued, originalFilename: "photo.heic", state: .discovered,
                    updatedAt: date)))
        // The queued revision runs, but the photo changed meanwhile: the backup holds the parked revision's bytes.
        parts.resolver.setModified(date.addingTimeInterval(60), for: source.identifier)
        _ = await parts.runner.runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(try parts.queue.entry(for: source, revision: queued)?.state, .completed)
        XCTAssertEqual(try parts.queue.entry(for: source, revision: current)?.state, .completed)
    }

    #if DEBUG
        /// A Back Up Again whose queue write and take-back both failed stays recorded. The person taps Back Up Again
        /// again: that choice is the one that reopens the photo, so it reports success and starts a pass.
        @MainActor
        func testBackUpAgainAfterAStuckBackUpAgainStartsAPass() async throws {
            let suite = "deletion-controller-stuck-pass-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var config = PhotoLibraryBackupController.Configuration(
                accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults)
            config.useProblemListFixture()
            let controller = PhotoLibraryBackupController(
                configuration: config,
                identityResolver: FakeIdentityResolver(), uploader: MockUploader(), replacementJournal: journal)
            await controller.waitForLaunchDeletionReplayForTesting()
            XCTAssertTrue(controller.installDeletedElsewhereFixtureForTesting())
            controller.setAccessStateForTesting(.full)
            controller.replacePassBodyForTesting {}
            let capturedItems = try await photoBackupProblemItems(controller)
            let item = try XCTUnwrap(capturedItems.first)
            let photo = try XCTUnwrap(item.source)
            let revision = try XCTUnwrap(item.revision)
            try journal.recordDeletionDecision(.backUpAgain(revision), revisions: [revision], for: photo)
            XCTAssertFalse(controller.isSyncing)

            let scope = try XCTUnwrap(
                BackupProblemSnapshot.listed(in: photoBackupQueueStore(controller))?.targets(.backUpAgain))
            let request = try XCTUnwrap(controller.bulkPhotoActions.prepare(scope, action: .backUpAgain))
            var started = false
            controller.idleTimerHook = { if $0 { started = true } }
            XCTAssertTrue(controller.startProblemAction(request))
            await controller.bulkPhotoActions.waitUntilFinished()
            await controller.bulkCompletionTask?.value
            XCTAssertTrue(started)
            XCTAssertEqual(
                try controller.queueStoreForTesting?.entry(for: photo, revision: revision)?.state, .discovered)
            XCTAssertNil(journal.entry(for: photo).deletionDecision)
            await controller.shutdown()
        }

        @MainActor
        func testBackUpAgainRefusesARejectedDecisionWithoutStartingAPass() async throws {
            let suite = "deletion-controller-refused-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults,
                    runtimeSignals: .wiFiWithMobileDataOff),
                identityResolver: FakeIdentityResolver(), uploader: MockUploader(), replacementJournal: journal)
            XCTAssertTrue(controller.installDeletedElsewhereFixtureForTesting())
            controller.setAccessStateForTesting(.full)
            controller.replacePassBodyForTesting {}
            let capturedItems = try await photoBackupProblemItems(controller)
            let item = try XCTUnwrap(capturedItems.first)
            let rejected = BackupFailedItem(
                id: item.id, filename: item.filename, reason: item.reason, isPermanent: item.isPermanent,
                issue: .remoteDraftStale, source: item.source, revision: item.revision)
            XCTAssertFalse(choose(controller, .backUpAgain, rejected))
            XCTAssertFalse(controller.isSyncing)
            XCTAssertNil(controller.activeExecutionRunID)
            let refreshedItems1 = try await photoBackupProblemItems(controller)
            XCTAssertEqual(refreshedItems1, [item])
            XCTAssertTrue(journal.entry(for: try XCTUnwrap(item.source)).isEmpty)
            await controller.shutdown()
        }
    #endif

    /// #1811: the list offers Back Up Again for a photo that ended deleted in Proton, and a choice trusts the stored
    /// row, not only the item that the person tapped.
    @MainActor
    func testAStaleItemNeverChangesARowThatItDoesNotDescribe() async throws {
        let suite = "deletion-controller-stale-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        let revision = UploadBackupRevision(date: date)
        func park(_ state: UploadBackupSyncQueueState, _ kind: BackupIssueKind) throws -> BackupFailedItem {
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: source, revision: revision, originalFilename: "photo.heic", state: .discovered,
                        updatedAt: date)))
            XCTAssertTrue(
                queue.updateState(
                    source: source, revision: revision, state: state, attempts: nil,
                    lastError: BackupIssueRecord(kind: kind, detail: "Removed").persistedValue, updatedAt: date))
            return BackupFailedItem(entry: try XCTUnwrap(queue.entry(for: source, revision: revision)))
        }
        let asked = try park(.failedPermanent, .deletedElsewhere)
        let kept = try park(.skippedRemoteDeletion, .remoteDeletion)
        // The item says that the question is open, the row says that the photo ended: Keep Deleted has nothing to keep.
        XCTAssertFalse(choose(controller, .keepDeleted, asked))
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .skippedRemoteDeletion)
        // The item says that the photo ended, the row says that the question is open: Keep Deleted is not offered.
        _ = try park(.failedPermanent, .deletedElsewhere)
        XCTAssertFalse(choose(controller, .keepDeleted, kept))
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .failedPermanent)
        XCTAssertTrue(journal.entry(for: source).isEmpty)
        await controller.shutdown()
        queue.close()
    }

    /// #1811: Back Up Again on the newest row of a photo that ended deleted in Proton also settles an older row that
    /// still waits for the question, so the list and the counts agree while the newest revision is checked.
    @MainActor
    func testBackUpAgainOnAnEndedRowSettlesAnOlderOpenQuestion() async throws {
        let suite = "deletion-controller-older-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        let older = UploadBackupRevision(rawValue: 1)
        let newer = UploadBackupRevision(rawValue: 2)
        for (revision, state, kind) in [
            (older, UploadBackupSyncQueueState.failedPermanent, BackupIssueKind.deletedElsewhere),
            (newer, .skippedRemoteDeletion, .remoteDeletion),
        ] {
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: source, revision: revision, originalFilename: "photo.heic", state: .discovered,
                        updatedAt: date)))
            XCTAssertTrue(
                queue.updateState(
                    source: source, revision: revision, state: state, attempts: nil,
                    lastError: BackupIssueRecord(kind: kind, detail: "Removed").persistedValue, updatedAt: date))
        }
        let listed = try await photoBackupProblemItems(controller)
        let item = try XCTUnwrap(listed.first)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(item.revision, newer)
        XCTAssertTrue(choose(controller, .backUpAgain, item))
        XCTAssertEqual(try queue.entry(for: source, revision: newer)?.state, .discovered)
        XCTAssertEqual(try queue.entry(for: source, revision: older)?.state, .dismissedFailure)
        await controller.shutdown()
        queue.close()
    }

    @MainActor
    func testControllerMapsDecisionRowsAndWritesBothChoicesWithoutDismissal() async throws {
        let suite = "deletion-controller-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        let revision = UploadBackupRevision(date: date)
        func seed() async throws -> BackupFailedItem {
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: source, revision: revision, originalFilename: "photo.heic", state: .discovered,
                        updatedAt: date)))
            XCTAssertTrue(
                queue.updateState(
                    source: source, revision: revision, state: .failedPermanent, attempts: nil,
                    lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                    updatedAt: date))
            let capturedItems = try await photoBackupProblemItems(controller)
            return try XCTUnwrap(capturedItems.first)
        }
        let item = try await seed()
        XCTAssertEqual(item.issue, .deletedElsewhere)
        XCTAssertTrue(item.isPermanent)
        XCTAssertFalse(item.isRetryable)
        let list = await controller.problemSnapshot()
        XCTAssertNil(list?.targets(.hide))
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .failedPermanent)
        choose(controller, .keepDeleted, item)
        XCTAssertTrue(journal.entry(for: source).keptDeleted == true)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .skippedRemoteDeletion)
        // The kept photo stays in the list of the group, with Back Up Again as its one action.
        let kept = try await photoBackupProblemItems(controller)
        XCTAssertEqual(kept.map(\.issue), [.remoteDeletion])
        XCTAssertEqual(kept.first?.section, .deletedInProton)
        XCTAssertEqual(queue.summary()!.skippedRemoteDeletions, 1)
        XCTAssertEqual(queue.summary()!.uploaded, 0)
        let keptItem = try XCTUnwrap(kept.first)
        XCTAssertFalse(choose(controller, .keepDeleted, keptItem), "nothing is left to keep")
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .skippedRemoteDeletion)
        choose(controller, .backUpAgain, keptItem)
        XCTAssertEqual(journal.entry(for: source).backUpAgainRevision, revision)
        XCTAssertNil(journal.entry(for: source).keptDeleted)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .discovered)
        XCTAssertNil(try queue.entry(for: source, revision: revision)?.lastError)
        await controller.shutdown()
        queue.close()
    }

    func testB1ReplayReadFaultsPreserveTheIncompleteMarkerAndRows() async throws {
        for route in ["queue-count", "catalog-count", "marker", "page"] {
            let queue = try XCTUnwrap(
                UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("\(route)-queue.sqlite")))
            let catalog = try XCTUnwrap(
                PhotoLibraryCatalogManifestStore(url: directory.appendingPathComponent("\(route)-catalog.sqlite")))
            let state = try XCTUnwrap(
                UploadBackupStateManifestStore(url: directory.appendingPathComponent("\(route)-state.sqlite")))
            defer {
                queue.close()
                catalog.close()
                state.close()
            }
            let info = PhotoBackupAssetInfo(
                localIdentifier: "kept", creationDate: nil, modificationDate: date,
                pixelWidth: 10, pixelHeight: 10, durationSeconds: 0, isLivePhoto: false, isVideo: false,
                resources: [.init(role: .originalPhoto, originalFilename: "photo.jpg", mimeType: "image/jpeg")])
            XCTAssertTrue(catalog.upsertBatch([PhotoLibraryCatalogMapper.entry(for: info, observedAt: date)]))
            XCTAssertTrue(queue.setCatalogReplayState(.inProgress))
            let sql =
                route == "queue-count"
                ? "SELECT COUNT(*) FROM backup_sync_queue;"
                : route == "catalog-count"
                    ? "SELECT is_removed, COUNT(*)"
                    : route == "marker"
                        ? "SELECT value FROM backup_sync_queue_info"
                        : "SELECT local_id, cloud_id, creation_date"
            let fault = try SQLiteReadInterrupt(
                in: route == "catalog-count" || route == "page" ? catalog as Any : queue as Any,
                matching: sql)
            defer { fault.stop() }
            let engine = UploadBackupSyncEngine(preflight: .init(store: state), queue: queue)
            do {
                try await PhotoLibraryBackupController.replayCatalogIfQueueNeedsRecovery(
                    catalogStore: catalog, queueStore: queue, engine: engine, retryRows: PhotoLibraryCatalogRetryRows())
                XCTFail("An unknown \(route) must stop replay")
            } catch {
                XCTAssertEqual(error as? UploadError, .internalFailure(.localStateUnavailable))
            }
            XCTAssertTrue(fault.fired, route)
            XCTAssertEqual(queue.catalogReplayState(), .inProgress, route)
            XCTAssertEqual(queue.count(), 0, route)
        }
    }

    #if DEBUG
        @MainActor
        func testB1UnknownDismissalReasonKeepsTheDecisionRow() async throws {
            let suite = "dismissal-unknown-reason-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            let row = UploadBackupSyncQueueEntry(
                source: source, revision: UploadBackupRevision(date: date), originalFilename: "photo.heic",
                state: .failedPermanent,
                lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                updatedAt: date)
            XCTAssertTrue(queue.upsert(row))
            XCTAssertTrue(
                queue.updateState(
                    source: source, revision: row.revision, state: .failedPermanent, attempts: nil,
                    lastError: BackupIssueRecord(kind: .remoteDraftStale, detail: "stale").persistedValue,
                    updatedAt: date))
            let scope = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue)?.targets(.hide))
            XCTAssertTrue(
                queue.updateState(
                    source: source, revision: row.revision, state: row.state,
                    attempts: nil, lastError: row.lastError, updatedAt: date))
            let fault = try SQLiteReadInterrupt(in: queue, matching: "WHERE rowid IN (")
            XCTAssertNil(scope.changeNotices(0..<1, hide: true))
            fault.stop()
            XCTAssertTrue(fault.fired)
            XCTAssertEqual(
                try queue.entry(for: row.source, revision: row.revision), row,
                "An unknown reason must not dismiss a deletion decision")
            XCTAssertTrue(queue.isOperational())
            XCTAssertEqual(scope.changeNotices(0..<1, hide: true), 0, "A changed reason invalidates consent")
            await controller.shutdown()
        }
    #endif

    /// The row of the tapped item cannot be read. The person sees the local-state message, and neither the journal nor
    /// the row changes (#1153).
    #if DEBUG
        @MainActor
        func testAnUnreadableRowOfTheTappedItemRefusesTheDeletionChoiceWithTheLocalStateMessage() async throws {
            let suite = "deletion-unreadable-row-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            let row = UploadBackupSyncQueueEntry(
                source: source, revision: UploadBackupRevision(date: date), originalFilename: "photo.heic",
                state: .failedPermanent,
                lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                updatedAt: date)
            XCTAssertTrue(queue.upsert(row))
            let scope = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue)?.targets(.keepDeleted))
            let beforeJournal = journal.entry(for: source)
            let fault = try SQLiteReadInterrupt(in: queue, matching: "WHERE rowid IN (")
            let request = try XCTUnwrap(controller.bulkPhotoActions.prepare(scope, action: .keepDeleted))
            XCTAssertTrue(controller.startProblemAction(request))
            await controller.bulkPhotoActions.waitUntilFinished()
            fault.stop()
            XCTAssertTrue(fault.fired)
            XCTAssertEqual(
                controller.makeProblemListSession().fixedActionMessage,
                L10n.string("backup.error_local_state_unavailable"))
            XCTAssertEqual(journal.entry(for: source), beforeJournal)
            XCTAssertEqual(try queue.entry(for: row.source, revision: row.revision), row)

            await controller.shutdown()
        }
    #endif

    /// Dismissing a problem whose queue row cannot be read shows the local-state message that the deletion choice
    /// shows, and changes nothing. A row that is certainly gone stays silent, and a dismissal that works shows none (#1153).
    #if DEBUG
        @MainActor
        func testDismissingAProblemWithAnUnreadableRowShowsTheLocalStateMessage() async throws {
            let suite = "dismissal-unreadable-message-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            let row = UploadBackupSyncQueueEntry(
                source: source, revision: UploadBackupRevision(date: date), originalFilename: "photo.heic",
                state: .failedPermanent,
                lastError: BackupIssueRecord(kind: .remoteDraftStale, detail: "Stale").persistedValue,
                updatedAt: date)
            XCTAssertTrue(queue.upsert(row))
            let session = controller.makeProblemListSession()
            let scope = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue)?.targets(.hide))
            var other = row
            other.revision = UploadBackupRevision(date: date.addingTimeInterval(60))
            XCTAssertTrue(queue.upsert(other))
            let obsolete = try await hideNotice(scope, on: controller)
            XCTAssertFalse(obsolete)
            XCTAssertNil(session.fixedActionMessage, "A superseded row is no failure")
            let current = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue)?.targets(.hide))
            let fault = try SQLiteReadInterrupt(in: queue, matching: "WHERE rowid IN (")
            let refused = try await hideNotice(current, on: controller)
            fault.stop()
            XCTAssertFalse(refused)
            XCTAssertTrue(fault.fired)
            XCTAssertEqual(session.fixedActionMessage, UploadError.InternalFailure.localStateMessage)
            await session.shutdown()
            XCTAssertEqual(try queue.entry(for: row.source, revision: row.revision), row, "the row stays as it was")
            await controller.shutdown()
        }

        /// The open list drops a problem only when the controller dismissed it. A row that could not be read stays in
        /// the list, as a deletion choice that did not commit stays (#1153).
        @MainActor
        func testAProblemThatCouldNotBeDismissedStaysInTheOpenList() async throws {
            let suite = "dismissal-list-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            // Two photos: the list shows one row per photo.
            let rows = [0.0, 60.0].map { offset in
                UploadBackupSyncQueueEntry(
                    source: UploadSourceIdentity(kind: source.kind, identifier: "\(source.identifier)-\(Int(offset))"),
                    revision: UploadBackupRevision(date: date.addingTimeInterval(offset)),
                    originalFilename: "photo.heic", state: .failedPermanent,
                    lastError: BackupIssueRecord(kind: .remoteDraftStale, detail: "Stale").persistedValue,
                    updatedAt: date)
            }
            for row in rows { XCTAssertTrue(queue.upsert(row)) }
            let session = controller.makeProblemListSession()
            session.requestRefresh()
            await session.waitUntilIdle()
            XCTAssertEqual(session.rows.count, 2)
            let unreadable = try XCTUnwrap(session.rows.first { $0.item.revision == rows[0].revision }?.key)
            let readable = try XCTUnwrap(session.rows.first { $0.item.revision == rows[1].revision }?.key)
            let scope = try XCTUnwrap(session.snapshot?.targets(.hide, selected: [unreadable]))
            let fault = try SQLiteReadInterrupt(in: queue, matching: "WHERE rowid IN (")
            let refused = try await hideNotice(scope, on: controller)
            fault.stop()
            XCTAssertTrue(fault.fired)
            XCTAssertFalse(refused)
            XCTAssertTrue(session.rows.contains { $0.key == unreadable })
            XCTAssertTrue(queue.isOperational())
            let other = try XCTUnwrap(session.snapshot?.targets(.hide, selected: [readable]))
            let hidden = try await hideNotice(other, on: controller)
            XCTAssertTrue(hidden)
            XCTAssertNil(session.fixedActionMessage)
            let refreshed = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue))
            XCTAssertTrue(refreshed.rows.contains { $0.key == unreadable })
            XCTAssertFalse(refreshed.rows.contains { $0.key == readable })
            XCTAssertEqual(refreshed.counts[.hidden], 1)
            await session.shutdown()
            await controller.shutdown()
        }

        /// The list shows one row per photo (#1706). Hiding it hides every listed revision of that photo, so an older
        /// revision cannot take its place.
        @MainActor
        func testHidingAPhotoHidesEveryListedRevision() async throws {
            let suite = "dismissal-revisions-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            let rows = (0...201).map { offset in
                UploadBackupSyncQueueEntry(
                    source: source, revision: UploadBackupRevision(date: date.addingTimeInterval(Double(offset))),
                    originalFilename: "photo.heic", state: .failedPermanent,
                    lastError: BackupIssueRecord(kind: .remoteDraftStale, detail: "Stale").persistedValue,
                    updatedAt: date)
            }
            XCTAssertTrue(queue.upsertBatch(rows))
            let session = controller.makeProblemListSession()
            session.requestRefresh()
            await session.waitUntilIdle()
            XCTAssertEqual(session.rows.count, 1, "one row for the photo")
            let item = try XCTUnwrap(session.rows.first?.item)
            XCTAssertEqual(item.revision, rows.last?.revision)

            let scope = try XCTUnwrap(session.snapshot?.targets(.hide))
            let hidden = try await hideNotice(scope, on: controller)
            XCTAssertTrue(hidden)
            for row in rows {
                XCTAssertEqual(try queue.entry(for: row.source, revision: row.revision)?.state, .dismissedFailure)
            }
            session.requestRefresh()
            await session.waitUntilIdle()
            XCTAssertEqual(session.rows.map(\.item.id), [item.id])
            XCTAssertEqual(session.counts[.hidden], 1)
            XCTAssertFalse(session.rows[0].item.isDismissable)
            await session.shutdown()
            await controller.shutdown()
        }
    #endif

    @MainActor
    func testB1PartialRevisionReadStopsRemoteDeletionDecision() async throws {
        try await assertRemoteDecisionReadFailure(
            matching: "SELECT source_kind, source_id, resource, revision_us, state", afterRows: 2)
    }

    @MainActor
    func testB1UnknownRevisionReasonStopsRemoteDeletionDecision() async throws {
        try await assertRemoteDecisionReadFailure(
            matching: "AND source_kind=? AND source_id=?", occurrence: 2)
    }

    @MainActor
    private func assertRemoteDecisionReadFailure(
        matching: String, occurrence: Int = 1, afterRows: Int = 0
    ) async throws {
        let suite = "deletion-partial-revisions-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
        let queue = try photoBackupQueueStore(controller)
        let observer = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        defer { observer.close() }
        let rows = [date, date.addingTimeInterval(60), date.addingTimeInterval(120)].map { timestamp in
            UploadBackupSyncQueueEntry(
                source: source, revision: UploadBackupRevision(date: timestamp), originalFilename: "photo.heic",
                state: .failedPermanent,
                lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                updatedAt: date)
        }
        XCTAssertTrue(queue.upsert(rows[0]))
        for row in rows.dropFirst() { XCTAssertTrue(queue.upsert(row)) }
        let scope = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue)?.targets(.backUpAgain))
        let beforeJournal = journal.entry(for: source)
        let fault = try SQLiteReadInterrupt(
            in: queue, matching: matching, occurrence: occurrence, afterRows: afterRows)
        defer { fault.stop() }

        XCTAssertTrue(scope.decide(0..<1, keep: false, journal: journal, log: .system).failed)

        XCTAssertTrue(fault.fired, "The bulk statement must actually be interrupted")
        XCTAssertEqual(fault.tracedRows, afterRows, "The requested SQL fault must fire before any decision effects")
        XCTAssertTrue(queue.isOperational(), "The transient interrupt is forgotten once the database answers")
        XCTAssertEqual(
            journal.entry(for: source), beforeJournal,
            "An incomplete inventory must not choose the clicked older revision")
        for row in rows {
            XCTAssertEqual(
                try observer.entry(for: row.source, revision: row.revision), row,
                "An incomplete revision read must preserve the queue row and its existing reason")
        }
        await controller.shutdown()
    }

    // MARK: One decision writes all of its revisions or none (#1004)

    /// The second sibling write fails once. The fault counts statements, so the result does not depend on the order
    /// of the revisions or on timing; every run must give the same answer.
    #if DEBUG
        @MainActor
        func testAFailedSiblingWriteChangesNoRevisionAndRestoresTheChoice() async throws {
            for keepDeleted in [false, true] {
                for run in 0..<20 {
                    let label = "\(keepDeleted ? "keep" : "again")-\(run)"
                    let result = try await decideWithSiblingWriteFault(
                        keepDeleted: keepDeleted, failingWrite: 2, name: label)
                    XCTAssertTrue(result.fired, "\(label): the second sibling write must actually fail")
                    XCTAssertFalse(result.decided, label)
                    XCTAssertEqual(
                        result.rowsAfter, result.rowsBefore.map(Optional.some),
                        "\(label): a failed decision must leave every revision and its reason unchanged")
                    XCTAssertEqual(result.restoreAttempts, 1, label)
                    XCTAssertEqual(result.journalAfter, result.journalBefore, "\(label): the earlier choice returns")
                    XCTAssertEqual(
                        result.reloadedJournal, result.journalBefore, "\(label): the restored choice is on disk")
                    XCTAssertNotEqual(result.reloadedJournal.keptDeleted, true, label)
                    XCTAssertEqual(result.message, L10n.string("backup.error_local_state_unavailable"), label)
                    XCTAssertEqual(
                        result.lines.filter { $0.hasPrefix("decision.") },
                        ["decision.notSaved choice=\(keepDeleted ? "keepDeleted" : "backUpAgain")"],
                        "\(label): the choice came back, so only the refusal is logged")
                }
            }
        }
    #endif

    /// When the earlier choice cannot be written back either, the decision still reports no change and the log
    /// names only the kind of choice.
    #if DEBUG
        @MainActor
        func testAFailedRestoreAfterAFailedSiblingWriteStillReportsNoChange() async throws {
            for keepDeleted in [false, true] {
                let label = keepDeleted ? "refused-keep" : "refused-again"
                let result = try await decideWithSiblingWriteFault(
                    keepDeleted: keepDeleted, failingWrite: 2, refusesRestore: true, name: label)
                XCTAssertTrue(result.fired, label)
                XCTAssertFalse(result.decided, "\(label): no silent success")
                XCTAssertEqual(result.rowsAfter, result.rowsBefore.map(Optional.some), label)
                XCTAssertEqual(result.restoreAttempts, 1, label)
                XCTAssertEqual(result.message, L10n.string("backup.error_local_state_unavailable"), label)
                let choice = keepDeleted ? "keepDeleted" : "backUpAgain"
                XCTAssertEqual(
                    result.lines.filter { $0.hasPrefix("decision.") },
                    ["decision.choiceNotRestored choice=\(choice)", "decision.notSaved choice=\(choice)"], label)
                for line in result.lines {
                    XCTAssertFalse(line.contains(source.identifier), label)
                    XCTAssertFalse(line.contains(directory.path), label)
                    XCTAssertFalse(line.contains("photo.heic"), label)
                }
                // A choice that could not be taken back is replayed at the next start.
                if keepDeleted {
                    XCTAssertEqual(result.journalAfter.keptDeleted, true, label)
                } else {
                    XCTAssertEqual(result.journalAfter.backUpAgainRevision, result.rowsBefore.last?.revision, label)
                }
            }
        }
    #endif

    /// The journal keeps a choice whose queue write failed and that it could not take back. The person made that
    /// choice, so the next start writes it to every revision the decision saw, as a healthy decision does.
    #if DEBUG
        @MainActor
        func testAChoiceThatCouldNotBeTakenBackIsAppliedAtTheNextStart() async throws {
            for keepDeleted in [false, true] {
                let label = keepDeleted ? "restart-keep" : "restart-again"
                let result = try await decideWithSiblingWriteFault(
                    keepDeleted: keepDeleted, failingWrite: 2, refusesRestore: true, name: label)
                XCTAssertTrue(result.fired, label)
                XCTAssertFalse(result.decided, label)
                XCTAssertEqual(result.rowsAfter, result.rowsBefore.map(Optional.some), label)

                let rowsAfterStart = try await rowsAfterRestart(name: label, revisions: result.rowsBefore)
                XCTAssertEqual(
                    rowsAfterStart.map { $0?.state },
                    keepDeleted
                        ? [.skippedRemoteDeletion, .skippedRemoteDeletion, .skippedRemoteDeletion]
                        : [.dismissedFailure, .dismissedFailure, .discovered],
                    "\(label): the next start applies the saved choice")
                XCTAssertEqual(
                    rowsAfterStart.map { BackupIssueRecord.decode($0?.lastError)?.kind },
                    keepDeleted ? [.remoteDeletion, .remoteDeletion, .remoteDeletion] : [nil, nil, nil], label)
            }
        }
    #endif

    /// Starts a controller on the saved account, observes its replay write, then shuts down and reads the queue.
    #if DEBUG
        @MainActor
        private func rowsAfterRestart(
            name: String, revisions: [UploadBackupSyncQueueEntry]
        ) async throws -> [UploadBackupSyncQueueEntry?] {
            let account = directory.appendingPathComponent(name)
            let files = StorageFaultFiles()
            let journal = try XCTUnwrap(
                EditReplacementJournalFileStore(
                    accountDataDirectory: account.appendingPathComponent("journal"), fileSystem: files))
            let replayed = expectation(description: "startup settles the recorded choice")
            files.watch(failing: [], onStart: { _ in replayed.fulfill() })
            let suite = "deletion-restart-\(name)-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(accountDataDirectory: account, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
            await fulfillment(of: [replayed], timeout: 5)
            files.stopWatching()
            await controller.shutdown()
            let observer = try XCTUnwrap(
                UploadBackupSyncQueueManifestStore(
                    url: account.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
            defer { observer.close() }
            return try revisions.map { try observer.entry(for: $0.source, revision: $0.revision) }
        }
    #endif

    /// The replay at the start cannot read the recorded rows. The next pass replays before it scans, a full pass and a
    /// refresh scan alike.
    #if DEBUG
        @MainActor
        func testAPassReplaysAChoiceThatTheStartCouldNotRead() async throws {
            for refresh in [false, true] {
                let label = refresh ? "pass-join-refresh" : "pass-join-full"
                let pass = try PassFixture(directory: directory, name: label, refusedPendingReads: 1)
                defer { UserDefaults.standard.removePersistentDomain(forName: pass.suite) }
                try pass.recordChoiceWithoutQueueWrite()
                let controller = try pass.makeController()
                if refresh {
                    _ = await controller.backgroundRefreshScan()
                } else {
                    _ = await controller.backgroundCatchUp(owner: .iOSBackgroundTask)
                }
                await controller.shutdown()
                XCTAssertEqual(pass.journal.refusedPendingReadsLeft, 0, "\(label): the start replay was refused")
                XCTAssertEqual(try pass.parkedRowState(), .skippedRemoteDeletion, "\(label): the pass replayed")
                XCTAssertNil(pass.fileJournal.entry(for: pass.source).deletionDecision, label)
            }
        }
    #endif

    /// The replay of this launch finished. A choice recorded later, whose queue write and restore both failed, waits
    /// for the next launch or the next decision for its photo; a pass does not apply it.
    #if DEBUG
        @MainActor
        func testAChoiceRecordedAfterTheFinishedStartReplayWaitsForTheNextLaunch() async throws {
            let pass = try PassFixture(directory: directory, name: "pass-after-start", refusedPendingReads: 0)
            defer { UserDefaults.standard.removePersistentDomain(forName: pass.suite) }
            let controller = try pass.makeController()
            _ = await controller.backgroundCatchUp(owner: .iOSBackgroundTask)
            try pass.recordChoiceWithoutQueueWrite()
            _ = await controller.backgroundCatchUp(owner: .iOSBackgroundTask)
            await controller.shutdown()
            XCTAssertEqual(try pass.parkedRowState(), .failedPermanent)
            XCTAssertNotNil(pass.fileJournal.entry(for: pass.source).deletionDecision)
            let next = try pass.makeController()
            _ = await next.backgroundCatchUp(owner: .iOSBackgroundTask)
            await next.shutdown()
            XCTAssertEqual(try pass.parkedRowState(), .skippedRemoteDeletion, "the next launch applies it")
        }
    #endif

    /// After shutdown the queue is closed. A tap from a problem list that is still on screen is refused without a
    /// message, and neither the journal nor the queue changes.
    #if DEBUG
        @MainActor
        func testADecisionAfterShutdownIsRefusedSilently() async throws {
            let pass = try PassFixture(directory: directory, name: "decision-after-shutdown", refusedPendingReads: 0)
            defer { UserDefaults.standard.removePersistentDomain(forName: pass.suite) }
            let controller = try pass.makeController()
            let items = try await photoBackupProblemItems(controller)
            let item = try XCTUnwrap(items.first { $0.source == pass.source })
            let entryBefore = pass.fileJournal.entry(for: pass.source)
            XCTAssertNil(controller.lastMessage)
            await controller.shutdown()

            XCTAssertFalse(choose(controller, .keepDeleted, item))

            XCTAssertNil(controller.lastMessage, "nothing can be done, so the app stays silent")
            XCTAssertEqual(pass.fileJournal.entry(for: pass.source), entryBefore)
            XCTAssertEqual(try pass.parkedRowState(), .failedPermanent)
        }
    #endif

    /// One parked photo on its own account, with the real journal behind a journal that can refuse reads. A pass needs
    /// backup on, full access, and a scan that does not ask PhotoKit. The app is in the background, as in a task window:
    /// a refresh scan in the foreground would start a full pass after it, and that pass replays on its own.
    #if DEBUG
        @MainActor
        private struct PassFixture {
            let account: URL
            let fileJournal: EditReplacementJournalFileStore
            let journal: RefusingJournal
            let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "pass-photo")
            let row: UploadBackupSyncQueueEntry
            let suite = "deletion-pass-\(UUID().uuidString)"

            init(directory: URL, name: String, refusedPendingReads: Int) throws {
                account = directory.appendingPathComponent(name)
                let journalDirectory = account.appendingPathComponent("journal")
                try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
                fileJournal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: journalDirectory))
                journal = RefusingJournal(inner: fileJournal, refusedPendingReads: refusedPendingReads)
                row = UploadBackupSyncQueueEntry(
                    source: source, revision: .init(rawValue: 1), originalFilename: "photo.heic",
                    state: .failedPermanent,
                    lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                    updatedAt: Date(timeIntervalSince1970: 1_720_000_001))
                let queue = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: queueURL))
                defer { queue.close() }
                XCTAssertTrue(queue.upsert(row))
            }

            var queueURL: URL { account.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName) }

            /// The state that a decision leaves when its queue write and its restore both failed.
            func recordChoiceWithoutQueueWrite() throws {
                try fileJournal.recordDeletionDecision(.keptDeleted, revisions: [row.revision], for: source)
            }

            func makeController() throws -> PhotoLibraryBackupController {
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                let controller = PhotoLibraryBackupController(
                    configuration: .init(
                        accountDataDirectory: account, databasePolicy: .conservative, defaults: defaults,
                        runtimeSignals: .wiFiInTheBackground),
                    identityResolver: FakeIdentityResolver(), uploader: MockUploader(), replacementJournal: journal)
                XCTAssertTrue(controller.installDeletedElsewhereFixtureForTesting())
                controller.setAccessStateForTesting(.full)
                controller.replaceScanForTesting {}
                return controller
            }

            func parkedRowState() throws -> UploadBackupSyncQueueState? {
                let queue = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: queueURL))
                defer { queue.close() }
                return try queue.entry(for: source, revision: row.revision)?.state
            }
        }
    #endif

    #if DEBUG
        @MainActor
        func testAHealthyDecisionWritesEveryRevisionWithoutRestoring() async throws {
            for keepDeleted in [false, true] {
                let label = keepDeleted ? "healthy-keep" : "healthy-again"
                let result = try await decideWithSiblingWriteFault(
                    keepDeleted: keepDeleted, failingWrite: nil, name: label)
                XCTAssertTrue(result.decided, label)
                XCTAssertEqual(result.restoreAttempts, 0, label)
                XCTAssertEqual(
                    result.rowsAfter.map { $0?.state },
                    keepDeleted
                        ? [.skippedRemoteDeletion, .skippedRemoteDeletion, .skippedRemoteDeletion]
                        : [.dismissedFailure, .dismissedFailure, .discovered], label)
                if keepDeleted {
                    XCTAssertEqual(result.reloadedJournal.keptDeleted, true, label)
                    XCTAssertNil(result.reloadedJournal.backUpAgainRevision, label)
                } else {
                    XCTAssertNil(result.reloadedJournal.keptDeleted, label)
                    XCTAssertEqual(result.reloadedJournal.backUpAgainRevision, result.rowsBefore.last?.revision, label)
                }
                XCTAssertNil(result.message, label)
                XCTAssertFalse(result.lines.contains { $0.hasPrefix("decision.") }, label)
            }
        }
    #endif

    /// The journal saves the choice, then its compaction fails: the saved choice is the decision, so the queue
    /// writes follow and nothing reports a failure while `keptDeleted` stays on disk.
    #if DEBUG
        @MainActor
        func testACompactionFailureAfterTheSavedChoiceStillCompletesTheDecision() async throws {
            for keepDeleted in [true, false] {
                let label = keepDeleted ? "compaction-keep" : "compaction-again"
                let result = try await decideWithSiblingWriteFault(
                    keepDeleted: keepDeleted, failingWrite: nil, name: label, journalLines: 1_000)
                XCTAssertEqual(
                    result.journalLines, 1_002, "\(label): the choice and settle lines survive failed compactions")
                XCTAssertNil(result.reloadedJournal.deletionDecision)
                XCTAssertTrue(result.decided, "\(label): a saved choice is the decision")
                if !result.decided {
                    XCTAssertNotEqual(
                        result.reloadedJournal.keptDeleted, true, "\(label): no choice outlives a refusal")
                }
                XCTAssertEqual(
                    result.rowsAfter.map { $0?.state },
                    keepDeleted
                        ? [.skippedRemoteDeletion, .skippedRemoteDeletion, .skippedRemoteDeletion]
                        : [.dismissedFailure, .dismissedFailure, .discovered], label)
                XCTAssertEqual(
                    result.reloadedJournal.deletionChoice,
                    keepDeleted ? .keptDeleted : .backUpAgain(result.rowsBefore[2].revision), label)
            }
        }
    #endif

    /// The restore saves the earlier choice, then its compaction fails: the choice is back, so no line may say that
    /// it is not.
    #if DEBUG
        @MainActor
        func testACompactionFailureWhileRestoringStillRestoresWithoutAFailureLine() async throws {
            for keepDeleted in [true, false] {
                let label = keepDeleted ? "restore-compaction-keep" : "restore-compaction-again"
                let result = try await decideWithSiblingWriteFault(
                    keepDeleted: keepDeleted, failingWrite: 2, name: label, journalLines: 999)
                XCTAssertTrue(result.fired, label)
                XCTAssertEqual(result.journalLines, 1_001, "\(label): the restore's compaction must actually fail")
                XCTAssertFalse(result.decided, label)
                XCTAssertEqual(result.rowsAfter, result.rowsBefore.map(Optional.some), label)
                XCTAssertEqual(result.reloadedJournal, result.journalBefore, "\(label): the earlier choice is back")
                XCTAssertEqual(
                    result.lines.filter { $0.hasPrefix("decision.") },
                    ["decision.notSaved choice=\(keepDeleted ? "keepDeleted" : "backUpAgain")"],
                    "\(label): no line says that the choice did not come back")
            }
        }
    #endif

    /// The runner clears the choice while the failed queue write runs, for example after it backed up another
    /// revision. The restore must not bring the earlier Keep Deleted back over that newer state.
    #if DEBUG
        @MainActor
        func testARestoreKeepsANewerChoiceWrittenDuringTheFailedQueueWrite() async throws {
            let result = try await decideWithSiblingWriteFault(
                keepDeleted: false, failingWrite: 2, name: "newer-clear",
                seed: { [source] journal, _ in try journal.recordKeptDeletionForFixture(for: source) },
                duringFailedWrite: { [source] journal in try? journal.clearDeletionChoice(for: source) })
            XCTAssertTrue(result.fired)
            XCTAssertFalse(result.decided)
            XCTAssertEqual(result.rowsAfter, result.rowsBefore.map(Optional.some))
            XCTAssertEqual(
                result.reloadedJournal.deletionChoice,
                EditReplacementDeletionChoice(keptDeleted: nil, backUpAgainRevision: nil, deletionCheckStartedAt: nil),
                "the newer cleared choice stays")
            XCTAssertEqual(result.lines.filter { $0.hasPrefix("decision.") }, ["decision.notSaved choice=backUpAgain"])
        }
    #endif

    /// Another field of the entry changes while the failed queue write runs: the restore takes back only the choice.
    #if DEBUG
        @MainActor
        func testARestoreKeepsOtherFieldsWrittenDuringTheFailedQueueWrite() async throws {
            let meanwhile = PhotoUID(volumeID: "vol", nodeID: "meanwhile")
            let result = try await decideWithSiblingWriteFault(
                keepDeleted: true, failingWrite: 2, name: "newer-field",
                duringFailedWrite: { [source] journal in try? journal.addSuperseded(meanwhile, for: source) })
            XCTAssertTrue(result.fired)
            XCTAssertFalse(result.decided)
            XCTAssertEqual(result.reloadedJournal.deletionChoice, result.journalBefore.deletionChoice)
            XCTAssertTrue(result.reloadedJournal.superseded.contains(meanwhile), "the newer field stays")
            XCTAssertEqual(
                result.reloadedJournal.superseded.filter { $0 != meanwhile }, result.journalBefore.superseded)
        }
    #endif

    /// An earlier Keep Deleted is the state before the decision, so a failed Back Up Again brings it back.
    #if DEBUG
        @MainActor
        func testAFailedBackUpAgainRestoresAnEarlierKeepDeleted() async throws {
            let result = try await decideWithSiblingWriteFault(
                keepDeleted: false, failingWrite: 2, name: "earlier-keep",
                seed: { [source] journal, _ in
                    try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "gone"), for: source)
                    try journal.recordKeptDeletionForFixture(for: source)
                })
            XCTAssertTrue(result.fired)
            XCTAssertFalse(result.decided)
            XCTAssertEqual(result.journalBefore.keptDeleted, true)
            XCTAssertEqual(result.reloadedJournal, result.journalBefore)
            XCTAssertEqual(result.rowsAfter, result.rowsBefore.map(Optional.some))
        }
    #endif

    private struct DecisionWriteRun {
        let decided: Bool
        let fired: Bool
        let rowsBefore: [UploadBackupSyncQueueEntry]
        let rowsAfter: [UploadBackupSyncQueueEntry?]
        let journalBefore: EditReplacementJournalEntry
        let journalAfter: EditReplacementJournalEntry
        let reloadedJournal: EditReplacementJournalEntry
        let restoreAttempts: Int
        let message: String?
        let lines: [String]
        let journalLines: Int
    }

    /// Three parked revisions of one photo, an earlier choice in the real journal file, and the real queue store.
    /// `failingWrite` interrupts that occurrence of the per-revision state write once, nil for none.
    /// `seed` replaces the earlier choice. `duringFailedWrite` runs while the failing queue statement executes.
    /// `journalLines` pads the journal log to that many lines and then makes its folder read-only, so the line that
    /// passes 1,000 lines saves but its compaction fails.
    #if DEBUG
        @MainActor
        private func decideWithSiblingWriteFault(
            keepDeleted: Bool, failingWrite: Int?, refusesRestore: Bool = false, name: String,
            seed: ((EditReplacementJournalFileStore, [UploadBackupRevision]) throws -> Void)? = nil,
            duringFailedWrite: ((EditReplacementJournalFileStore) -> Void)? = nil, journalLines: Int? = nil
        ) async throws -> DecisionWriteRun {
            let account = directory.appendingPathComponent(name)
            let journalDirectory = account.appendingPathComponent("journal")
            try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
            let fileJournal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: journalDirectory))
            let journal = RefusingJournal(inner: fileJournal, refusesRestore: refusesRestore)
            let revisions = [date, date.addingTimeInterval(60), date.addingTimeInterval(120)].map {
                UploadBackupRevision(date: $0)
            }
            if let seed {
                try seed(fileJournal, revisions)
            } else {
                try fileJournal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "gone"), for: source)
                if keepDeleted {
                    try fileJournal.backUpAgain(revision: revisions[0], for: source)
                } else {
                    try fileJournal.startDeletionCheck(at: date, for: source)
                }
            }
            let logURL = journalDirectory.appendingPathComponent(EditReplacementJournalFileStore.logFileName)
            func logLineCount() throws -> Int {
                try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n").count
            }
            if let journalLines {
                let padding = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "padding")
                var waits = false
                while try logLineCount() < journalLines {
                    if waits {
                        try fileJournal.clearDeletionCheck(for: padding)
                    } else {
                        try fileJournal.startDeletionCheck(at: date, for: padding)
                    }
                    waits.toggle()
                }
                XCTAssertEqual(try logLineCount(), journalLines, name)
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: journalDirectory.path)
            }
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: journalDirectory.path)
            }
            let suite = "deletion-atomic-\(name)-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let lines = RecordedLogLines()
            var configuration = PhotoLibraryBackupController.Configuration(
                accountDataDirectory: account, databasePolicy: .conservative, defaults: defaults)
            configuration.backgroundLog = BackgroundWorkLog { lines.append($1) }
            let controller = PhotoLibraryBackupController(
                configuration: configuration, identityResolver: nil, uploader: MockUploader(),
                replacementJournal: journal)
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            let observer = try XCTUnwrap(
                UploadBackupSyncQueueManifestStore(
                    url: account.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
            defer { observer.close() }
            let rows = revisions.map { revision in
                UploadBackupSyncQueueEntry(
                    source: source, revision: revision, originalFilename: "photo.heic", state: .failedPermanent,
                    lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                    updatedAt: date)
            }
            XCTAssertTrue(queue.upsertBatch(rows), name)
            let scope = try XCTUnwrap(
                BackupProblemSnapshot.listed(in: queue)?.targets(keepDeleted ? .keepDeleted : .backUpAgain))
            let journalBefore = journal.entry(for: source)
            let fault = try failingWrite.map {
                try SQLiteReadInterrupt(
                    in: queue, matching: "attempts=COALESCE(?, attempts)", occurrence: $0,
                    onFire: duringFailedWrite.map { body in { body(fileJournal) } })
            }
            let result = scope.decide(0..<1, keep: keepDeleted, journal: journal, log: configuration.backgroundLog)
            let decided = result.changed == 1
            fault?.stop()
            let rowsAfter = try rows.map { try observer.entry(for: $0.source, revision: $0.revision) }
            let journalAfter = journal.entry(for: source)
            let message = result.failed ? UploadError.InternalFailure.localStateMessage : nil
            await controller.shutdown()
            let journalLinesAfter = try logLineCount()
            let reloaded = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: journalDirectory))
            return DecisionWriteRun(
                decided: decided, fired: fault?.fired ?? false, rowsBefore: rows, rowsAfter: rowsAfter,
                journalBefore: journalBefore, journalAfter: journalAfter, reloadedJournal: reloaded.entry(for: source),
                restoreAttempts: journal.restoreAttempts, message: message, lines: lines.values,
                journalLines: journalLinesAfter)
        }
    #endif

    /// A sibling revision whose stored receipt no longer decodes is unknown, not absent: the decision must not skip
    /// it and choose an older revision (#1004 B2, row 15). The healthy and the single-revision routes are pinned by
    /// testOneChoiceSettlesEveryParkedRevisionOfThePhoto and testControllerMapsDecisionRowsAndWritesBothChoices.
    #if DEBUG
        @MainActor
        func testACorruptSiblingReceiptStopsTheDecisionInsteadOfChoosingAnOlderRevision() async throws {
            for keepDeleted in [false, true] {
                let account = directory.appendingPathComponent("corrupt-receipt-\(keepDeleted)")
                try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
                let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: account))
                let suite = "deletion-corrupt-receipt-\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let controller = PhotoLibraryBackupController(
                    configuration: .init(
                        accountDataDirectory: account, databasePolicy: .conservative, defaults: defaults),
                    identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
                let queue = try XCTUnwrap(controller.queueStoreForTesting)
                let rows = [date, date.addingTimeInterval(60)].map { timestamp in
                    UploadBackupSyncQueueEntry(
                        source: source, revision: UploadBackupRevision(date: timestamp), originalFilename: "photo.heic",
                        state: .failedPermanent,
                        lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                        updatedAt: date)
                }
                XCTAssertTrue(queue.upsertBatch(rows))
                let scope = try XCTUnwrap(
                    BackupProblemSnapshot.listed(in: queue)?.targets(keepDeleted ? .keepDeleted : .backUpAgain))
                let url = account.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)
                var handle: OpaquePointer?
                XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
                XCTAssertEqual(
                    sqlite3_exec(
                        handle,
                        "UPDATE backup_sync_queue SET remote_commit_reconciliation=X'7B' "
                            + "WHERE revision_us=\(rows[1].revision.rawValue);", nil, nil, nil),
                    SQLITE_OK)
                sqlite3_close(handle)

                let decided = scope.decide(0..<1, keep: keepDeleted, journal: journal, log: .system).changed > 0

                XCTAssertFalse(decided, "an unknown sibling stops the decision")
                XCTAssertTrue(journal.entry(for: source).isEmpty, "no choice for a revision the decision cannot see")
                var observer: OpaquePointer?
                XCTAssertEqual(sqlite3_open(url.path, &observer), SQLITE_OK)
                var stmt: OpaquePointer?
                XCTAssertEqual(
                    sqlite3_prepare_v2(
                        observer, "SELECT state, last_error FROM backup_sync_queue ORDER BY revision_us;", -1, &stmt,
                        nil),
                    SQLITE_OK)
                var states: [String] = []
                var errors: [String?] = []
                while sqlite3_step(stmt) == SQLITE_ROW {
                    states.append(String(cString: sqlite3_column_text(stmt, 0)))
                    errors.append(sqlite3_column_text(stmt, 1).map { String(cString: $0) })
                }
                sqlite3_finalize(stmt)
                sqlite3_close(observer)
                XCTAssertEqual(states, ["failedPermanent", "failedPermanent"], "no revision changes state")
                XCTAssertEqual(errors, rows.map(\.lastError), "no reason changes")
                await controller.shutdown()
            }
        }
    #endif

    @MainActor
    func testOneChoiceSettlesEveryParkedRevisionOfThePhoto() async throws {
        let suite = "deletion-revisions-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: nil, uploader: MockUploader(), replacementJournal: journal)
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        let older = UploadBackupRevision(date: date)
        let newer = UploadBackupRevision(date: date.addingTimeInterval(60))
        func park() async throws -> BackupFailedItem {
            // A kept newest revision would hide the older row from the list, so the newest waits again first.
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: source, revision: newer, originalFilename: "photo.heic", state: .discovered,
                        updatedAt: date)))
            for revision in [older, newer] {
                XCTAssertTrue(
                    queue.upsert(
                        .init(
                            source: source, revision: revision, originalFilename: "photo.heic", state: .discovered,
                            updatedAt: date)))
                XCTAssertTrue(
                    queue.updateState(
                        source: source, revision: revision, state: .failedPermanent, attempts: nil,
                        lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                        updatedAt: date))
                if revision == older {
                    let items = try await photoBackupProblemItems(controller)
                    XCTAssertEqual(items.map(\.revision), [newer])
                }
            }
            let items = try await photoBackupProblemItems(controller)
            return try XCTUnwrap(items.first)
        }
        let newest = try await park()
        XCTAssertTrue(choose(controller, .keepDeleted, newest))
        XCTAssertEqual(try queue.entry(for: source, revision: older)?.state, .skippedRemoteDeletion)
        XCTAssertEqual(try queue.entry(for: source, revision: newer)?.state, .skippedRemoteDeletion)
        let capturedItems = try await photoBackupProblemItems(controller)
        XCTAssertEqual(capturedItems.map(\.revision), [newer], "one row for the photo, at its newest revision")
        XCTAssertEqual(capturedItems.map(\.issue), [.remoteDeletion])

        let again = try await park()
        choose(controller, .backUpAgain, again)
        XCTAssertEqual(journal.entry(for: source).backUpAgainRevision, newer, "consent covers the newest version")
        XCTAssertEqual(try queue.entry(for: source, revision: newer)?.state, .discovered)
        XCTAssertEqual(try queue.entry(for: source, revision: older)?.state, .dismissedFailure)
        let refreshedItems1 = try await photoBackupProblemItems(controller)
        XCTAssertTrue(refreshedItems1.filter { $0.issue == .deletedElsewhere }.isEmpty)
        await controller.shutdown()
        queue.close()
    }

    /// Restoring a deleted pending edit is the person's answer: when its earlier upload left the Proton trash for
    /// good, the edit backs up without asking. A photo without an earlier upload records nothing.
    @MainActor
    func testRestoringADeletedEditConsentsToItsBackup() async throws {
        let suite = "deletion-restore-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func info(_ id: String) -> PhotoBackupAssetInfo {
            PhotoBackupAssetInfo(
                localIdentifier: id, creationDate: date, modificationDate: date.addingTimeInterval(60),
                pixelWidth: 4032, pixelHeight: 3024, durationSeconds: 0, isLivePhoto: false, isVideo: false,
                resources: [.init(role: .originalPhoto, originalFilename: "\(id).heic", mimeType: "image/heic")])
        }
        let plain = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "plain-photo")
        let catalog = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
        for id in [source.identifier, plain.identifier] {
            XCTAssertTrue(catalog.upsertBatch([PhotoLibraryCatalogMapper.entry(for: info(id), observedAt: date)]))
        }
        catalog.close()
        try addEarlierUpload()
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: FakeIdentityResolver(), uploader: MockUploader(), replacementJournal: journal)

        let returned = await controller.returnToBackup(identifiers: [source.identifier, plain.identifier])

        XCTAssertTrue(returned)
        let entry = PhotoLibraryCatalogMapper.entry(for: info(source.identifier), observedAt: date)
        let edit = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: PhotoLibraryCatalogMapper.info(for: entry)))
        XCTAssertEqual(journal.entry(for: source).backUpAgainRevision, edit.snapshot.revision)
        XCTAssertTrue(journal.entry(for: plain).isEmpty, "an unedited photo needs no answer")
        await controller.shutdown()
    }

    /// Settled photos whose Proton copy a complete listing no longer shows, and the controller that checks them again.
    /// A photo's name tells its case: an `edited` photo has an older settled revision than the catalog, a
    /// `left-library` photo is not in the catalog, and an `overtaken` photo has a newer row.
    private struct RecheckFixture {
        let controller: PhotoLibraryBackupController
        let checker: FakeChecker
        let identities: FakeIdentityStore
        let queue: UploadBackupSyncQueueManifestStore
        let candidates: [String: UploadBackupAssetCandidate]
        let requests: [PendingBackupRecheck]
        let lines: RecordedLogLines
        let defaults: UserDefaults
        let suite: String

        func cleanup() {
            queue.close()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @MainActor
    private func makeRecheckFixture(_ ids: [String]) throws -> RecheckFixture {
        let suite = "recheck-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let catalog = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
        func candidate(_ id: String, cataloged: Bool = true) throws -> UploadBackupAssetCandidate {
            let info = PhotoBackupAssetInfo(
                localIdentifier: id, creationDate: date, modificationDate: date.addingTimeInterval(60),
                pixelWidth: 4032, pixelHeight: 3024, durationSeconds: 0, isLivePhoto: false, isVideo: false,
                resources: [.init(role: .originalPhoto, originalFilename: "\(id).heic", mimeType: "image/heic")])
            let entry = PhotoLibraryCatalogMapper.entry(for: info, observedAt: date)
            if cataloged { XCTAssertTrue(catalog.upsertBatch([entry])) }
            return try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: PhotoLibraryCatalogMapper.info(for: entry)))
        }
        var candidates: [String: UploadBackupAssetCandidate] = [:]
        for id in ids { candidates[id] = try candidate(id, cataloged: id != "left-library") }
        catalog.close()
        let checker = FakeChecker()
        let identities = FakeIdentityStore()
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        var requests: [PendingBackupRecheck] = []
        for id in ids {
            let photo = try XCTUnwrap(candidates[id])
            let revision =
                id == "edited"
                ? UploadBackupRevision(rawValue: photo.snapshot.revision.rawValue - 1) : photo.snapshot.revision
            let row = UploadBackupSyncQueueEntry(
                source: photo.snapshot.source, revision: revision, originalFilename: "\(id).heic",
                state: .alreadyBackedUp, updatedAt: date)
            XCTAssertTrue(queue.upsert(row))
            if id == "overtaken" {
                // A newer row of the photo refuses the reopen of the settled one.
                XCTAssertTrue(
                    queue.upsert(
                        UploadBackupSyncQueueEntry(
                            source: photo.snapshot.source,
                            revision: UploadBackupRevision(rawValue: photo.snapshot.revision.rawValue + 1),
                            originalFilename: "\(id).heic", state: .discovered, updatedAt: date)))
            }
            XCTAssertTrue(
                identities.upsert(
                    UploadIdentityRecord(
                        source: photo.snapshot.source, filename: "\(id).heic", correctedName: "\(id).heic",
                        fileSize: 20, modificationDate: date, sha1Hex: "sha-\(id)", nameHash: "nh-\(id)",
                        contentHash: "ch-\(id)", hashKeyEpoch: "epoch", remoteVolumeID: "vol",
                        remoteLinkID: "link-\(id)", outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue,
                        updatedAt: date)))
            requests.append(
                PendingBackupRecheck(
                    key: PendingSourceKey(kind: .photoLibraryAsset, identifier: id),
                    row: UploadBackupQueueRowState(
                        source: row.source, revision: row.revision, state: row.state,
                        originalFilename: row.originalFilename, updatedAt: row.updatedAt),
                    remote: PhotoUID(volumeID: "vol", nodeID: "link-\(id)")))
        }
        let lines = RecordedLogLines()
        var configuration = PhotoLibraryBackupController.Configuration(
            accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults)
        configuration.backgroundLog = BackgroundWorkLog { lines.append($1) }
        let controller = PhotoLibraryBackupController(
            configuration: configuration, identityResolver: FakeIdentityResolver(), uploader: MockUploader(),
            editReplacement: EditedPhotoReplacement(
                remote: FakeEditReplacementRemote(), albums: FakeAlbumCarryOver(), relations: checker,
                identities: identities, journal: journal))
        return RecheckFixture(
            controller: controller, checker: checker, identities: identities, queue: queue, candidates: candidates,
            requests: requests, lines: lines, defaults: defaults, suite: suite)
    }

    /// A photo whose Proton copy a complete listing no longer shows goes back to the duplicate check only when the
    /// server confirms that the copy is no longer an active main photo. Then the manifest forgets that copy, so the
    /// check asks the server, and the settled row waits again. A copy that the server still shows, an answer that
    /// proves nothing (a draft, no State, no photo data), a newer revision and a photo that left the library change
    /// nothing. A row that does not reopen gives the manifest its record back. The background log counts the answers.
    @MainActor
    func testRecheckingASettledPhotoAsksTheServerAndForgetsTheManifestLink() async throws {
        let ids = [
            "trashed", "trashed-no-photo-data", "deleted", "listed-late", "unclear", "draft", "stateless", "edited",
            "left-library", "overtaken", "related",
        ]
        let fixture = try makeRecheckFixture(ids)
        defer { fixture.cleanup() }
        let (controller, checker, identities, queue) = (
            fixture.controller, fixture.checker, fixture.identities, fixture.queue
        )
        let (candidates, requests) = (fixture.candidates, fixture.requests)
        checker.linkVisibilityByID["link-trashed"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1_720_000_000)
        // A link in the trash with its trash time proves the person's deletion also when the answer has no photo data,
        // as the duplicate check reads it.
        checker.linkVisibilityByID["link-trashed-no-photo-data"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1_720_000_000,
            hasExplicitPhotoState: false)
        checker.linkVisibilityByID["link-deleted"] = .some(nil)
        checker.linkVisibilityByID["link-listed-late"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        checker.linkVisibilityByID["link-unclear"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: false)
        // An unfinished upload: no trash time, so the duplicate check reads it as not final too.
        checker.linkVisibilityByID["link-draft"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, isExplicitDraft: true)
        // An answer without a State proves nothing, also for a link that looks active.
        checker.linkVisibilityByID["link-stateless"] = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil)
        checker.linkVisibilityByID["link-edited"] = .some(nil)
        checker.linkVisibilityByID["link-left-library"] = .some(nil)
        checker.linkVisibilityByID["link-overtaken"] = .some(nil)
        // Now a related file of another photo, such as an earlier photo that a merge folded into another one.
        checker.linkVisibilityByID["link-related"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "other-main", hasExplicitState: true)

        // A failed server read proves nothing: every photo waits for the next listing and nothing changes.
        checker.linkVisibilityError = URLError(.notConnectedToInternet)
        let failed = await controller.recheckBackup(requests)
        XCTAssertEqual(failed.count, ids.count)
        XCTAssertTrue(failed.values.allSatisfy { $0 == .notDone })
        let deleted = try XCTUnwrap(candidates["deleted"])
        XCTAssertEqual(identities.record(for: deleted.snapshot.source)?.remoteLinkID, "link-deleted")
        checker.linkVisibilityError = nil

        let outcomes = await controller.recheckBackup(requests)

        let expected: [String: PendingBackupRecheckOutcome] = [
            "trashed": .reopened, "trashed-no-photo-data": .reopened, "deleted": .reopened,
            "listed-late": .stillInProton, "unclear": .notDone,
            "draft": .notDone, "stateless": .notDone, "edited": .unchanged, "left-library": .unchanged,
            "overtaken": .notDone, "related": .reopened,
        ]
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: outcomes.map { ($0.key.identifier, $0.value) }), expected)
        for id in ids {
            let photo = try XCTUnwrap(candidates[id])
            let reopened = expected[id] == .reopened
            let revision = try XCTUnwrap(requests.first { $0.key.identifier == id }?.row.revision)
            XCTAssertEqual(
                try queue.entry(for: photo.snapshot.source, revision: revision)?.state,
                reopened ? .discovered : .alreadyBackedUp, id)
            XCTAssertEqual(
                identities.record(for: photo.snapshot.source)?.remoteLinkID, reopened ? nil : "link-\(id)", id)
        }
        XCTAssertEqual(
            fixture.lines.values.filter { $0.hasPrefix("recheck.answered") },
            [
                "recheck.answered active=0 trashed=0 absent=0 related=0 unclear=0 readFailed=11 reopened=0",
                "recheck.answered active=1 trashed=2 absent=4 related=1 unclear=3 readFailed=0 reopened=4",
            ])
        await controller.shutdown()
    }

    @MainActor
    func testADraftWithoutPhotoDataAndWithATrashDateDoesNotReopenTheBackup() async throws {
        let fixture = try makeRecheckFixture(["draft"])
        defer { fixture.cleanup() }
        let photo = try XCTUnwrap(fixture.candidates["draft"])
        fixture.checker.linkVisibilityByID["link-draft"] = .init(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1,
            hasExplicitPhotoState: false, isExplicitDraft: true)

        let outcomes = await fixture.controller.recheckBackup(fixture.requests)

        XCTAssertEqual(outcomes[PendingSourceKey(photo.snapshot.source)], .notDone)
        XCTAssertEqual(
            try fixture.queue.entry(for: photo.snapshot.source, revision: photo.snapshot.revision)?.state,
            .alreadyBackedUp)
        XCTAssertEqual(fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID, "link-draft")
        await fixture.controller.shutdown()
    }

    @MainActor
    func testARefusedRecheckKeepsAnUploadSavedAfterTheOldLinkWasForgotten() async throws {
        let fixture = try makeRecheckFixture(["overtaken"])
        defer { fixture.cleanup() }
        let photo = try XCTUnwrap(fixture.candidates["overtaken"])
        fixture.checker.linkVisibilityByID["link-overtaken"] = .some(nil)
        var newer = try XCTUnwrap(fixture.identities.record(for: photo.snapshot.source))
        newer.remoteLinkID = "new-upload"
        newer.updatedAt = date.addingTimeInterval(30)
        fixture.identities.onForget = { [store = fixture.identities, newer] in
            XCTAssertTrue(store.upsert(newer))
        }
        let outcomes = await fixture.controller.recheckBackup(fixture.requests)

        XCTAssertFalse(outcomes.values.contains(.reopened))
        XCTAssertEqual(fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID, "new-upload")
        fixture.identities.onForget = nil
        await fixture.controller.shutdown()
    }

    func testRestoringAForgottenBindingRequiresTheSameManifestRow() throws {
        let store = try XCTUnwrap(UploadIdentityManifestStore(url: directory.appendingPathComponent("binding.sqlite")))
        defer { store.close() }
        let record = UploadIdentityRecord(
            source: source, filename: "photo.heic", correctedName: "photo.heic", fileSize: 20,
            modificationDate: date, sha1Hex: "sha", nameHash: "name", contentHash: "content", hashKeyEpoch: "epoch",
            remoteVolumeID: "volume", remoteLinkID: "old", outcome: "uploaded", updatedAt: date)
        XCTAssertTrue(store.upsert(record))
        XCTAssertTrue(store.forgetRemoteLinks(["old"], of: source))
        XCTAssertTrue(store.restoreForgottenRemoteLink(record))
        XCTAssertEqual(store.record(for: source), record)

        XCTAssertTrue(store.forgetRemoteLinks(["old"], of: source))
        var newer = record
        newer.remoteLinkID = "new"
        XCTAssertTrue(store.upsert(newer))
        XCTAssertFalse(store.restoreForgottenRemoteLink(record))
        XCTAssertEqual(store.record(for: source), newer)

        XCTAssertTrue(store.forgetRemoteLinks(["new"], of: source))
        let forgotten = try XCTUnwrap(store.record(for: source))
        var recomputed = forgotten
        recomputed.updatedAt = date.addingTimeInterval(30)
        XCTAssertTrue(store.upsert(recomputed))
        XCTAssertFalse(store.restoreForgottenRemoteLink(record))
        XCTAssertEqual(store.record(for: source), recomputed)
    }

    /// The server omits the link of a photo that Proton deleted for good, so the check reopens its settled row. The
    /// duplicate check then decides alone. It waits for a copy that is not final, and uploads nothing past it.
    @MainActor
    func testTheDuplicateCheckAfterAReopenedRowWaitsForACopyThatIsNotFinal() async throws {
        let fixture = try makeRecheckFixture(["deleted"])
        defer { fixture.cleanup() }
        fixture.checker.linkVisibilityByID["link-deleted"] = .some(nil)

        let outcomes = await fixture.controller.recheckBackup(fixture.requests)

        XCTAssertEqual(outcomes.values.map { $0 }, [.reopened])
        let photo = try XCTUnwrap(fixture.candidates["deleted"])
        XCTAssertNil(
            fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID, "the manifest forgot the link")
        let check = UploadDedupePipeline(
            store: fixture.identities, checker: fixture.checker, replacementJournal: journal)
        let file = descriptor(source: photo.snapshot.source)
        let probe = try await check.resolve(file)
        await check.uploadDidFail(file)
        // Another device's unfinished upload: the duplicate answer lists the copy without a State, and the server
        // read omits its link or leaves its state unclear.
        for answer: RemoteLinkVisibility? in [
            nil,
            RemoteLinkVisibility(isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, isExplicitDraft: true),
            RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil),
        ] {
            fixture.checker.remoteItemsByNameHash[probe.identity.nameHash] = [
                RemotePhotoDuplicate(
                    nameHash: probe.identity.nameHash, contentHash: probe.identity.contentHash, linkState: nil,
                    linkID: "link-deleted")
            ]
            fixture.checker.linkVisibilityByID["link-deleted"] = .some(answer)
            // The check keeps the state that its first read gave for a short time, so each answer needs a new read.
            await check.invalidateCachedRemoteState()
            let readsBefore = fixture.checker.linkVisibilityCallCount

            do {
                let result = try await check.resolve(file)
                XCTFail("the check must wait, but decided \(result.decision)")
            } catch let error as UploadError {
                XCTAssertEqual(error, .internalFailure(.remoteCopyNotFinal), String(describing: answer))
            }
            XCTAssertGreaterThan(
                fixture.checker.linkVisibilityCallCount, readsBefore, "the check read \(String(describing: answer))")
            XCTAssertNil(
                fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID, "nothing records a backup")
        }
        await fixture.controller.shutdown()
    }

    #if DEBUG
        /// A recheck changes the queue and the manifest only while no pass runs and no instant work retires. A pass that
        /// runs, a retirement and a shutdown leave every photo for the next listing, and the server is not asked.
        @MainActor
        func testARecheckWaitsWhileAPassRunsOrInstantWorkRetiresOrTheControllerShutsDown() async throws {
            let fixture = try makeRecheckFixture(["deleted"])
            defer { fixture.cleanup() }
            let controller = fixture.controller
            fixture.checker.linkVisibilityByID["link-deleted"] = .some(nil)
            let photo = try XCTUnwrap(fixture.candidates["deleted"])
            let revision = try XCTUnwrap(fixture.requests.first?.row.revision)
            func assertUntouched(_ reason: String, file: StaticString = #filePath, line: UInt = #line) async throws {
                let outcomes = await controller.recheckBackup(fixture.requests)
                XCTAssertEqual(outcomes.values.map { $0 }, [.notDone], reason, file: file, line: line)
                XCTAssertEqual(fixture.checker.linkVisibilityCallCount, 0, reason, file: file, line: line)
                XCTAssertEqual(
                    try fixture.queue.entry(for: photo.snapshot.source, revision: revision)?.state, .alreadyBackedUp,
                    reason, file: file, line: line)
                XCTAssertEqual(
                    fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID, "link-deleted", reason,
                    file: file, line: line)
            }

            let (stream, endPass) = AsyncStream.makeStream(of: Void.self)
            let pass = Task { for await _ in stream { return } }
            XCTAssertTrue(controller.installSyncRunForTesting(runID: "pass", task: pass))
            try await assertUntouched("a backup pass runs")
            endPass.yield()
            await pass.value
            await controller.finishSyncForTesting(runID: "pass")

            controller.setInstantWorkRetiringForTesting(true)
            try await assertUntouched("instant work retires")
            controller.setInstantWorkRetiringForTesting(false)

            let outcomes = await controller.recheckBackup(fixture.requests)
            XCTAssertEqual(outcomes.values.map { $0 }, [.reopened], "without a pass the same recheck reopens the row")
            XCTAssertEqual(try fixture.queue.entry(for: photo.snapshot.source, revision: revision)?.state, .discovered)
            XCTAssertNil(fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID)
            await controller.shutdown()
        }

        @MainActor
        func testARecheckCannotUseAnAnswerThatCrossedACompletedBackupPass() async throws {
            let fixture = try makeRecheckFixture(["deleted"])
            defer { fixture.cleanup() }
            let controller = fixture.controller
            let photo = try XCTUnwrap(fixture.candidates["deleted"])
            let row = try XCTUnwrap(fixture.requests.first?.row)
            fixture.checker.linkVisibilityByID["link-deleted"] = .some(nil)
            fixture.checker.visibilityLookupGate = { @MainActor in
                let pass = Task {}
                XCTAssertTrue(controller.installSyncRunForTesting(runID: "crossed-pass", task: pass))
                await pass.value
                await controller.finishSyncForTesting(runID: "crossed-pass")
                XCTAssertFalse(controller.isSyncing)
            }

            let outcomes = await controller.recheckBackup(fixture.requests)

            XCTAssertEqual(outcomes.values.map { $0 }, [.notDone])
            XCTAssertEqual(fixture.checker.linkVisibilityCallCount, 1)
            XCTAssertEqual(
                try fixture.queue.entry(for: photo.snapshot.source, revision: row.revision)?.state, .alreadyBackedUp)
            XCTAssertEqual(fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID, "link-deleted")
            await controller.shutdown()
        }

        /// Runs `work` on the main actor and returns when it ended. The read of the server answer runs on another
        /// thread while the main actor waits for it, so the main actor is free. On the main thread `work` runs at once.
        private static func onMainActor(_ work: @MainActor () -> Void) {
            if Thread.isMainThread {
                MainActor.assumeIsolated(work)
            } else {
                DispatchQueue.main.sync { MainActor.assumeIsolated(work) }
            }
        }

        /// The flag of a shutdown is set at once, but the stores close only after several awaits. A shutdown that starts
        /// while the server answers still stops the check, before it writes the manifest or reopens the row.
        @MainActor
        func testARecheckWhoseShutdownStartsWhileTheServerAnswersChangesNothing() async throws {
            let fixture = try makeRecheckFixture(["deleted"])
            defer { fixture.cleanup() }
            let controller = fixture.controller
            fixture.checker.linkVisibilityByID["link-deleted"] = .some(nil)
            let photo = try XCTUnwrap(fixture.candidates["deleted"])
            let revision = try XCTUnwrap(fixture.requests.first?.row.revision)
            fixture.checker.onVisibilityLookup = {
                Self.onMainActor { controller.markShuttingDownForTesting() }
            }

            let outcomes = await controller.recheckBackup(fixture.requests)

            XCTAssertEqual(outcomes.values.map { $0 }, [.notDone])
            XCTAssertEqual(
                try fixture.queue.entry(for: photo.snapshot.source, revision: revision)?.state, .alreadyBackedUp)
            XCTAssertEqual(fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID, "link-deleted")
            await controller.shutdown()
        }

        /// The state can change while the server answers: a pass that starts meanwhile finds the row as it was.
        @MainActor
        func testARecheckThatAPassOvertakesWhileTheServerAnswersChangesNothing() async throws {
            let fixture = try makeRecheckFixture(["deleted"])
            defer { fixture.cleanup() }
            let controller = fixture.controller
            fixture.checker.linkVisibilityByID["link-deleted"] = .some(nil)
            let photo = try XCTUnwrap(fixture.candidates["deleted"])
            let revision = try XCTUnwrap(fixture.requests.first?.row.revision)
            let pass = Task {}
            fixture.checker.onVisibilityLookup = {
                // The pass starts on the main actor before the answer returns.
                Self.onMainActor { XCTAssertTrue(controller.installSyncRunForTesting(runID: "pass", task: pass)) }
            }

            let outcomes = await controller.recheckBackup(fixture.requests)

            XCTAssertEqual(outcomes.values.map { $0 }, [.notDone])
            XCTAssertEqual(
                try fixture.queue.entry(for: photo.snapshot.source, revision: revision)?.state, .alreadyBackedUp)
            XCTAssertEqual(fixture.identities.record(for: photo.snapshot.source)?.remoteLinkID, "link-deleted")
            await controller.finishSyncForTesting(runID: "pass")
            await controller.shutdown()
        }
    #endif

    /// After a shutdown nothing changes either, and the server is not asked.
    @MainActor
    func testARecheckAfterShutdownChangesNothing() async throws {
        let fixture = try makeRecheckFixture(["deleted"])
        defer { fixture.cleanup() }
        fixture.checker.linkVisibilityByID["link-deleted"] = .some(nil)
        await fixture.controller.shutdown()

        let outcomes = await fixture.controller.recheckBackup(fixture.requests)

        XCTAssertEqual(outcomes.values.map { $0 }, [.notDone])
        XCTAssertEqual(fixture.checker.linkVisibilityCallCount, 0)
    }

    /// The restore of a photo is the person's newer answer. A deletion choice that is still recorded for the photo,
    /// because its queue write and its take-back both failed, is dropped with it and never applied afterwards.
    #if DEBUG
        @MainActor
        func testRestoringAPhotoDropsAStuckDeletionChoice() async throws {
            let suite = "deletion-restore-stuck-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let info = PhotoBackupAssetInfo(
                localIdentifier: source.identifier, creationDate: date, modificationDate: date.addingTimeInterval(60),
                pixelWidth: 4032, pixelHeight: 3024, durationSeconds: 0, isLivePhoto: false, isVideo: false,
                resources: [.init(role: .originalPhoto, originalFilename: "photo.heic", mimeType: "image/heic")])
            let catalog = try XCTUnwrap(
                PhotoLibraryCatalogManifestStore(
                    url: directory.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
            let catalogEntry = PhotoLibraryCatalogMapper.entry(for: info, observedAt: date)
            XCTAssertTrue(catalog.upsertBatch([catalogEntry]))
            catalog.close()
            let edit = try XCTUnwrap(
                PhotoBackupAssetPlanner.candidate(for: PhotoLibraryCatalogMapper.info(for: catalogEntry)))
            let parked = UploadBackupSyncQueueEntry(
                source: source, revision: UploadBackupRevision(date: date), originalFilename: "photo.heic",
                state: .failedPermanent,
                lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue, updatedAt: date
            )
            let queue = try XCTUnwrap(
                UploadBackupSyncQueueManifestStore(
                    url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
            defer { queue.close() }
            XCTAssertTrue(queue.upsert(parked))
            try addEarlierUpload()
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                identityResolver: FakeIdentityResolver(), uploader: MockUploader(), replacementJournal: journal)
            await controller.waitForLaunchDeletionReplayForTesting()
            try journal.recordDeletionDecision(.keptDeleted, revisions: [parked.revision], for: source)

            let returned = await controller.returnToBackup(identifiers: [source.identifier])

            XCTAssertTrue(returned)
            XCTAssertEqual(journal.entry(for: source).backUpAgainRevision, edit.snapshot.revision)
            XCTAssertNil(journal.entry(for: source).keptDeleted)
            XCTAssertNil(journal.entry(for: source).deletionDecision)
            await controller.shutdown()
            let done = await DeletionDecisionReplay.run(queue: queue, journal: journal, at: date)
            XCTAssertTrue(done)
            XCTAssertEqual(
                try queue.entry(for: source, revision: parked.revision), parked, "Keep Deleted never applies")
        }
    #endif

    /// "Back Up Again" on an excluded photo that was deleted in Apple Photos meanwhile succeeds and queues nothing,
    /// so the restore ends and the entry leaves the excluded list.
    @MainActor
    func testReturningAPhotoDeletedInApplePhotosQueuesNothing() async throws {
        let suite = "deletion-return-gone-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let info = PhotoBackupAssetInfo(
            localIdentifier: source.identifier, creationDate: date, modificationDate: date,
            pixelWidth: 4032, pixelHeight: 3024, durationSeconds: 0, isLivePhoto: false, isVideo: false,
            resources: [.init(role: .originalPhoto, originalFilename: "photo.heic", mimeType: "image/heic")])
        let catalog = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
        XCTAssertTrue(catalog.upsertBatch([PhotoLibraryCatalogMapper.entry(for: info, observedAt: date)]))
        XCTAssertTrue(catalog.markRemoved([source.identifier], removedAt: date.addingTimeInterval(60)).succeeded)
        catalog.close()
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: FakeIdentityResolver(), uploader: MockUploader(), replacementJournal: journal)

        let returned = await controller.returnToBackup(identifiers: [source.identifier])

        XCTAssertTrue(returned, "a photo that is gone needs nothing, so the restore completes")
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        defer { queue.close() }
        XCTAssertTrue(try queue.decisionRows(kind: .photoLibraryAsset, identifiers: [source.identifier]).isEmpty)
        XCTAssertFalse(controller.isSyncing)
        await controller.shutdown()
    }

    /// The person deletes a backed-up photo, empties the Proton trash, and restores the photo in the app. The
    /// backup state from before the delete must not settle the restored photo as backed up.
    /// Mutation: drop the `removeRecords` loop in `returnToBackup`; the stale completed record stays.
    @MainActor
    func testRestoringADeletedPhotoForgetsItsBackupStateFromBeforeTheDelete() async throws {
        let suite = "deletion-restore-state-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let info = PhotoBackupAssetInfo(
            localIdentifier: source.identifier, creationDate: date, modificationDate: date,
            pixelWidth: 4032, pixelHeight: 3024, durationSeconds: 0, isLivePhoto: false, isVideo: false,
            resources: [.init(role: .originalPhoto, originalFilename: "photo.heic", mimeType: "image/heic")])
        let catalog = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
        let entry = PhotoLibraryCatalogMapper.entry(for: info, observedAt: date)
        XCTAssertTrue(catalog.upsertBatch([entry]))
        catalog.close()
        let candidate = try XCTUnwrap(
            PhotoBackupAssetPlanner.candidate(for: PhotoLibraryCatalogMapper.info(for: entry)))
        let state = try XCTUnwrap(
            UploadBackupStateManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.stateDatabaseFileName)))
        defer { state.close() }
        XCTAssertTrue(
            state.upsert(
                UploadBackupAssetRecord(
                    source: candidate.snapshot.source, revision: candidate.snapshot.revision,
                    resourceCount: candidate.snapshot.resourceCount, pendingResourceCount: 0, updatedAt: date)))
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: FakeIdentityResolver(), uploader: MockUploader(), replacementJournal: journal)

        let returned = await controller.returnToBackup(identifiers: [source.identifier])

        XCTAssertTrue(returned)
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        defer { queue.close() }
        let row = try XCTUnwrap(queue.entry(for: candidate.snapshot.source, revision: candidate.snapshot.revision))
        XCTAssertNotEqual(
            row.state, .alreadyBackedUp,
            "the duplicate check must verify the photo again instead of trusting the state from before the delete")
        await controller.shutdown()
    }
}

/// The real journal file with three refusals a test can switch on: the restore of an earlier choice, the read of a
/// photo's recorded rows after a new choice, and the first `refusedPendingReads` reads of a photo's recorded rows.
final class RefusingJournal: EditReplacementJournaling, @unchecked Sendable {
    private let inner: EditReplacementJournalFileStore
    private let refusesRestore: Bool
    private let refusesReadAfterRecord: Bool
    private var recorded = false
    private let lock = NSLock()
    private var attempts = 0
    private var refusedReads: Int
    var restoreAttempts: Int { lock.withLock { attempts } }
    var refusedPendingReadsLeft: Int { lock.withLock { refusedReads } }

    init(
        inner: EditReplacementJournalFileStore, refusesRestore: Bool = false, refusesReadAfterRecord: Bool = false,
        refusedPendingReads: Int = 0
    ) {
        self.inner = inner
        self.refusesRestore = refusesRestore
        self.refusesReadAfterRecord = refusesReadAfterRecord
        refusedReads = refusedPendingReads
    }

    func restoreDeletionChoice(
        _ previous: EditReplacementDeletionChoice, ifStill written: EditReplacementDeletionChoice,
        for source: UploadSourceIdentity
    ) throws {
        lock.withLock { attempts += 1 }
        if refusesRestore { throw UploadError.backend("refused") }
        try inner.restoreDeletionChoice(previous, ifStill: written, for: source)
    }

    func recordDeletionDecision(
        _ choice: EditReplacementDeletionChoice, revisions: [UploadBackupRevision], for source: UploadSourceIdentity
    ) throws -> DeletionDecisionIntent {
        let intent = try inner.recordDeletionDecision(choice, revisions: revisions, for: source)
        lock.withLock { recorded = true }
        return intent
    }
    func pendingDeletionDecisionSources() -> [StoreLookup<UploadSourceIdentity>] {
        inner.pendingDeletionDecisionSources()
    }
    func pendingDeletionDecision(for source: UploadSourceIdentity) throws -> [DeletionDecisionRow] {
        let refuses = lock.withLock {
            guard refusedReads == 0 else {
                refusedReads -= 1
                return true
            }
            return refusesReadAfterRecord && recorded
        }
        if refuses { throw UploadError.backend("refused read") }
        return try inner.pendingDeletionDecision(for: source)
    }
    func settleDeletionDecision(id: UUID, for source: UploadSourceIdentity) throws {
        try inner.settleDeletionDecision(id: id, for: source)
    }
    func backUpAgain(revision: UploadBackupRevision, for source: UploadSourceIdentity) throws {
        try inner.backUpAgain(revision: revision, for: source)
    }
    func startDeletionCheck(at date: Date, for source: UploadSourceIdentity) throws {
        try inner.startDeletionCheck(at: date, for: source)
    }
    func clearDeletionCheck(for source: UploadSourceIdentity) throws { try inner.clearDeletionCheck(for: source) }
    func clearDeletionChoice(for source: UploadSourceIdentity) throws { try inner.clearDeletionChoice(for: source) }
    func entry(for source: UploadSourceIdentity) -> EditReplacementJournalEntry { inner.entry(for: source) }
    func supersededSourceIdentifiers() -> Set<String> { inner.supersededSourceIdentifiers() }
    func addSuperseded(_ uid: PhotoUID, for source: UploadSourceIdentity) throws {
        try inner.addSuperseded(uid, for: source)
    }
    func addRemoteSuperseded(_ uid: PhotoUID, for source: UploadSourceIdentity) throws {
        try inner.addRemoteSuperseded(uid, for: source)
    }
    func addProven(_ nodeID: String, inherited: [String], for source: UploadSourceIdentity) throws {
        try inner.addProven(nodeID, inherited: inherited, for: source)
    }
    func prepareToRetire(_ relatedByMain: [String: [String]], for source: UploadSourceIdentity) throws {
        try inner.prepareToRetire(relatedByMain, for: source)
    }
    func clearRetireIntent(_ nodeIDs: Set<String>, for source: UploadSourceIdentity) throws {
        try inner.clearRetireIntent(nodeIDs, for: source)
    }
    func settle(_ nodeIDs: Set<String>, related: Set<String>, trashed: Bool, for source: UploadSourceIdentity) throws {
        try inner.settle(nodeIDs, related: related, trashed: trashed, for: source)
    }
    func settleGone(_ nodeIDs: Set<String>, for source: UploadSourceIdentity) throws {
        try inner.settleGone(nodeIDs, for: source)
    }
    func recordUpload(edited: Bool, for source: UploadSourceIdentity) throws {
        try inner.recordUpload(edited: edited, for: source)
    }
    func unretire(_ nodeIDs: Set<String>, for source: UploadSourceIdentity) throws {
        try inner.unretire(nodeIDs, for: source)
    }
    func namesAnyLink(_ linkIDs: Set<String>) -> Bool { inner.namesAnyLink(linkIDs) }
}
