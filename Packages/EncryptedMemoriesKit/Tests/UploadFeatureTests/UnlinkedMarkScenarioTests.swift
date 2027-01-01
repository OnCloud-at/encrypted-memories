import CryptoKit
import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// The duplicates answer can hold a row with the name and the bytes of a photo but without a link, a LinkState and a
/// client identity (#1648). Proton's own iOS client reads it as a photo that the person deleted. The library backup
/// asks the person, in the existing question of a photo deleted elsewhere: Keep deleted or Back up again. These
/// scenarios run the real runner, pipeline, queue and journal against one shared fake server.
final class UnlinkedMarkScenarioTests: XCTestCase {
    private var harness: EditScenarioHarness!

    override func tearDownWithError() throws {
        try harness?.cleanup()
        harness = nil
    }

    /// Adds the unlinked mark of the photo's original and, for a Live Photo, of its video.
    private func markPhoto(live: Bool = false, link: String? = nil, clientUID: String? = nil) throws {
        let asset = try XCTUnwrap(harness.library.snapshot.first)
        var resources = [("\(asset.basename).HEIC", asset.original)]
        if live, let video = asset.pairedVideo { resources.append(("\(asset.basename).MOV", video)) }
        for (name, bytes) in resources {
            harness.server.addDuplicateRow(
                RemotePhotoDuplicate(
                    nameHash: "nh(\(name))",
                    contentHash: EditScenarioServer.contentHash(Data(Insecure.SHA1.hash(data: bytes))),
                    linkState: nil, linkID: link, clientUID: clientUID))
        }
    }

    private var uploads: Int { harness.server.steps.filter { $0.action.hasPrefix("upload") }.count }

    private func row(_ entry: UploadBackupSyncQueueEntry) throws -> UploadBackupSyncQueueEntry {
        try XCTUnwrap(harness.queue.entry(for: entry.source, revision: entry.revision))
    }

    /// Runs the deletion check to its end: the first check, the second after two minutes, the question after ten.
    private func reachQuestion(_ entry: UploadBackupSyncQueueEntry) async throws {
        harness.clock.advance(by: 5)
        await harness.pass()
        XCTAssertEqual(harness.state(of: entry), .discovered)
        XCTAssertEqual(
            BackupIssueRecord.decode(try row(entry).lastError)?.detail, L10n.string("backup.issue_deletion_check"))
        harness.clock.advance(by: 120)
        await harness.pass()
        XCTAssertEqual(harness.state(of: entry), .discovered, "no question before the bound")
        harness.clock.advance(by: 480)
        await harness.pass()
        XCTAssertEqual(harness.state(of: entry), .failedPermanent)
        XCTAssertEqual(BackupIssueRecord.decode(try row(entry).lastError)?.kind, .deletedElsewhere)
    }

    /// The choice as the problem list records it.
    private func choose(_ choice: EditReplacementDeletionChoice, for entry: UploadBackupSyncQueueEntry) async throws {
        let queue: UploadBackupSyncQueueManifestStore = harness.queue
        let journal: EditReplacementJournalFileStore = harness.journal
        let date = harness.clock.now
        XCTAssertTrue(
            try DeletionDecisionReplay.record(
                choice, revisions: [entry.revision], for: entry.source, queue: queue, journal: journal, at: date))
    }

    /// An unlinked mark, with a missing or an empty link, ends in the question without an upload and without an
    /// attempt, and no automatic retry follows.
    func testAnUnlinkedMarkAsksThePersonWithoutAnUploadOrAnAttempt() async throws {
        for link in [nil, ""] as [String?] {
            try harness?.cleanup()
            harness = try EditScenarioHarness()
            try markPhoto(link: link)
            let entry = try await harness.enqueue()

            try await reachQuestion(entry)

            XCTAssertEqual(uploads, 0, "\(String(describing: link))")
            XCTAssertEqual(try row(entry).attempts, 0, "\(String(describing: link))")
            _ = await harness.makeRetryableWorkEligibleNow()
            await harness.pass()
            XCTAssertEqual(harness.state(of: entry), .failedPermanent, "Back Up Now does not reopen the question")
            XCTAssertEqual(uploads, 0)
        }
    }

    /// Back up again uploads the photo and its Live Photo video once, past both marks, and ends the choice.
    func testBackUpAgainUploadsThePhotoAndItsVideoOnce() async throws {
        harness = try EditScenarioHarness(live: true)
        try markPhoto(live: true)
        let entry = try await harness.enqueue()
        try await reachQuestion(entry)

        try await choose(.backUpAgain(entry.revision), for: entry)
        XCTAssertEqual(harness.state(of: entry), .discovered)
        await harness.pass()

        XCTAssertEqual(harness.state(of: entry), .completed)
        XCTAssertEqual(uploads, 2, "the photo and its video upload once each")
        let main = try harness.liveMain()
        XCTAssertTrue(harness.server.links.contains { $0.mainLinkID == main.nodeID && $0.state == .active })
        XCTAssertNil(harness.journal.entry(for: entry.source).backUpAgainRevision, "the backup ends the choice")
        await harness.pass()
        XCTAssertEqual(uploads, 2, "no second copy")
    }

    /// Proton refuses the upload after Back up again because a file holds the name (code 2500, no draft). The refused
    /// upload created nothing; the row returns to the question without an attempt and without an automatic retry.
    func testANameConflictAfterBackUpAgainReturnsToTheQuestion() async throws {
        harness = try EditScenarioHarness()
        try markPhoto()
        let entry = try await harness.enqueue()
        try await reachQuestion(entry)
        harness.server.refuseUploads(with: UploadRemoteNameConflictError(message: "A file with that name exists"))

        try await choose(.backUpAgain(entry.revision), for: entry)
        await harness.pass()

        XCTAssertEqual(harness.server.uploadRequestCount, 1, "one try")
        XCTAssertEqual(uploads, 0, "no remote copy")
        XCTAssertEqual(harness.state(of: entry), .failedPermanent)
        XCTAssertEqual(BackupIssueRecord.decode(try row(entry).lastError)?.kind, .deletedElsewhere)
        XCTAssertEqual(try row(entry).attempts, 0)
        XCTAssertNil(harness.journal.entry(for: entry.source).backUpAgainRevision, "the choice covered one try")
        for _ in 0..<3 {
            harness.clock.advance(by: 3600)
            _ = await harness.makeRetryableWorkEligibleNow()
            await harness.pass()
        }
        try harness.relaunch()
        await harness.pass()
        XCTAssertEqual(harness.server.uploadRequestCount, 1, "no automatic retry, also after a relaunch")
        XCTAssertEqual(harness.state(of: entry), .failedPermanent)

        // The person can choose again; an accepted upload then backs the photo up.
        harness.server.refuseUploads(with: nil)
        try await choose(.backUpAgain(entry.revision), for: entry)
        await harness.pass()
        XCTAssertEqual(harness.state(of: entry), .completed)
        XCTAssertEqual(uploads, 1)
    }

    /// After Back up again, Proton accepts the main photo but refuses its Live Photo video with a name conflict. The
    /// main photo is in Proton, so the row keeps the earlier backend path and never returns to the question of a
    /// deleted photo.
    func testANameConflictOfTheVideoAfterBackUpAgainKeepsTheBackendPath() async throws {
        harness = try EditScenarioHarness(live: true)
        try markPhoto(live: true)
        let entry = try await harness.enqueue()
        try await reachQuestion(entry)
        harness.server.refuseUploads(
            with: UploadRemoteNameConflictError(message: "A file with that name exists"), relatedOnly: true)

        try await choose(.backUpAgain(entry.revision), for: entry)
        await harness.pass()

        XCTAssertEqual(uploads, 1, "the main photo uploaded once")
        let record = try XCTUnwrap(BackupIssueRecord.decode(try row(entry).lastError))
        XCTAssertNotEqual(harness.state(of: entry), .failedPermanent)
        XCTAssertEqual(record.kind, .remoteService)
        XCTAssertEqual(record.detail, "A file with that name exists")
        XCTAssertEqual(try row(entry).attempts, 1)
    }

    /// A name conflict of an upload that no Back up again covers keeps the earlier path: the backend error with its
    /// attempts.
    func testANameConflictWithoutTheChoiceKeepsTheBackendPath() async throws {
        harness = try EditScenarioHarness()
        harness.server.refuseUploads(with: UploadRemoteNameConflictError(message: "A file with that name exists"))
        let entry = try await harness.enqueue()

        harness.clock.advance(by: 5)
        await harness.pass()

        let record = try XCTUnwrap(BackupIssueRecord.decode(try row(entry).lastError))
        XCTAssertEqual(record.kind, .remoteService)
        XCTAssertEqual(record.detail, "A file with that name exists")
        XCTAssertEqual(try row(entry).attempts, 1)
        XCTAssertEqual(uploads, 0)
    }

    /// Keep deleted keeps the photo out, also after a relaunch and a full rescan.
    func testKeepDeletedKeepsThePhotoOutAfterRelaunchAndRescan() async throws {
        harness = try EditScenarioHarness()
        try markPhoto()
        let entry = try await harness.enqueue()
        try await reachQuestion(entry)

        harness.server.recordPersonDeletionWithoutLinks(of: "asset-1")
        try await choose(.keptDeleted, for: entry)
        XCTAssertEqual(harness.state(of: entry), .skippedRemoteDeletion)
        try harness.relaunch()
        _ = try await harness.fullRescan()
        _ = await harness.makeRetryableWorkEligibleNow()
        await harness.pass()

        XCTAssertEqual(harness.state(of: entry), .skippedRemoteDeletion)
        XCTAssertEqual(uploads, 0)
        let decision = try await harness.primaryDecision(for: entry)
        XCTAssertEqual(decision, .skip(.deletedRemotely, remoteLinkID: nil))
    }

    /// The person edits a backed-up photo, an earlier version replaces the upload, and the person empties the trash,
    /// which leaves an unlinked mark of the original. An undo brings the original bytes back while the edit is live
    /// in Proton: the mark is an earlier version, so the undo backs up without a question and without a loop of
    /// deletion checks.
    func testAnUndoPastAMarkOfAnEmptiedEarlierVersionBacksUp() async throws {
        harness = try EditScenarioHarness()
        try await harness.enqueue()
        await harness.drain()
        let original = try harness.liveMain()
        harness.library.edit("render-one", at: harness.clock.now)
        let edit = try await harness.enqueue()
        await harness.drain()
        // An earlier version of the app moved the original to the trash after its edit.
        try harness.journal.addSuperseded(original, for: edit.source)
        try harness.journal.settle([original.nodeID], related: [], trashed: true, for: edit.source)
        harness.server.personTrash(original)
        harness.server.personEmptyTrash()
        try markPhoto()
        let before = uploads

        harness.library.undo(at: harness.clock.now)
        let entry = try await harness.enqueue()
        for wait in [5.0, 130, 700] {
            harness.clock.advance(by: wait)
            await harness.pass()
        }

        XCTAssertEqual(harness.state(of: entry), .completed)
        XCTAssertEqual(uploads, before + 1)
        XCTAssertNil(harness.journal.entry(for: entry.source).deletionCheckStartedAt)
    }

    /// A row without a link that carries a client identity is another device's unfinished work, not a mark: the photo
    /// waits for the copy as before, without a question and without an upload.
    func testARowWithoutALinkButWithAClientIdentityKeepsWaiting() async throws {
        harness = try EditScenarioHarness()
        try markPhoto(clientUID: "other-device")
        let entry = try await harness.enqueue()

        harness.clock.advance(by: 5)
        await harness.pass()
        harness.clock.advance(by: 700)
        await harness.pass()

        XCTAssertEqual(harness.state(of: entry), .discovered)
        XCTAssertEqual(
            BackupIssueRecord.decode(try row(entry).lastError)?.detail,
            UploadError.internalFailure(.remoteCopyNotFinal).errorDescription)
        XCTAssertNil(harness.journal.entry(for: entry.source).deletionCheckStartedAt, "no question starts")
        XCTAssertEqual(uploads, 0)
    }
}
