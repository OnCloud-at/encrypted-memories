import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// The duplicate check of a row with this name and these bytes but without a link, a LinkState and a client
/// identity: an unlinked mark (#1648). The main photo of a library backup asks the person; every other answer shape
/// and every other source decide as before.
final class UnlinkedMarkPipelineTests: XCTestCase {
    private var store: FakeIdentityStore!
    private var hasher: FakeHasher!
    private var checker: FakeChecker!
    private var directory: URL!
    private var journal: EditReplacementJournalFileStore!
    private let revision = UploadBackupRevision(date: Date(timeIntervalSince1970: 1_700_000_000))

    override func setUpWithError() throws {
        store = FakeIdentityStore()
        hasher = FakeHasher()
        checker = FakeChecker()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("unlinked-mark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
    }

    override func tearDownWithError() throws {
        journal?.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func pipeline(journal: EditReplacementJournalFileStore? = nil) -> UploadDedupePipeline {
        UploadDedupePipeline(store: store, hasher: hasher, checker: checker, replacementJournal: journal)
    }

    private func photo(
        _ resource: UploadSourceIdentity.Resource = .primary, filename: String = "IMG_1.HEIC",
        kind: UploadSourceIdentity.Kind = .photoLibraryAsset, mainRemoteLinkID: String? = nil
    ) -> UploadResourceDescriptor {
        let descriptor = UploadResourceDescriptor(
            source: UploadSourceIdentity(kind: kind, identifier: "asset-1", resource: resource),
            fileURL: URL(fileURLWithPath: "/library/\(filename)"), filename: filename, fileSize: 1000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000), backupRevision: revision)
        return mainRemoteLinkID.map { descriptor.relatedTo(mainRemoteLinkID: $0) } ?? descriptor
    }

    /// The identity of `descriptor`, from a check without remote rows.
    private func identity(of descriptor: UploadResourceDescriptor) async throws -> UploadIdentity {
        let probe = pipeline()
        let result = try await probe.resolve(descriptor)
        if result.decision.uploadsBytes { await probe.uploadDidFail(descriptor) }
        return result.identity
    }

    private func mark(
        _ identity: UploadIdentity, link: String? = nil, state: RemotePhotoDuplicate.LinkState? = nil,
        clientUID: String? = nil, contentHash: String? = nil
    ) -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: identity.nameHash, contentHash: contentHash ?? identity.contentHash, linkState: state,
            linkID: link, clientUID: clientUID)
    }

    private func decision(
        of descriptor: UploadResourceDescriptor, rows: [RemotePhotoDuplicate], nameHash: String,
        journal: EditReplacementJournalFileStore? = nil
    ) async throws -> UploadDuplicateDecision {
        checker.remoteItemsByNameHash[nameHash] = rows
        let checking = pipeline(journal: journal)
        let result = try await checking.resolve(descriptor)
        if result.decision.uploadsBytes { await checking.uploadDidFail(descriptor) }
        return result.decision
    }

    // MARK: The question

    /// A mark with a missing or an empty link asks the person; no state read runs for it.
    func testAnUnlinkedMarkOfTheMainPhotoAsksThePerson() async throws {
        let d = photo()
        let identity = try await identity(of: d)
        for link in [nil, ""] as [String?] {
            let reads = checker.linkVisibilityCallCount
            let decided = try await decision(
                of: d, rows: [mark(identity, link: link)], nameHash: identity.nameHash, journal: journal)
            XCTAssertEqual(decided, .awaitDeletionCheck, "\(String(describing: link))")
            XCTAssertEqual(checker.linkVisibilityCallCount, reads, "no read of a mark")
        }
    }

    /// Back up again for this revision uploads past the mark; Keep deleted keeps the photo deleted.
    func testThePersonsChoiceDecidesTheMark() async throws {
        let d = photo()
        let identity = try await identity(of: d)
        try journal.backUpAgain(revision: revision, for: d.source)
        var decided = try await decision(of: d, rows: [mark(identity)], nameHash: identity.nameHash, journal: journal)
        XCTAssertEqual(decided, .upload)

        try journal.backUpAgain(revision: UploadBackupRevision(rawValue: revision.rawValue + 1), for: d.source)
        decided = try await decision(of: d, rows: [mark(identity)], nameHash: identity.nameHash, journal: journal)
        XCTAssertEqual(decided, .awaitDeletionCheck, "a choice for another revision asks again")

        try journal.clearDeletionChoice(for: d.source)
        try journal.recordKeptDeletionForFixture(for: d.source)
        decided = try await decision(of: d, rows: [mark(identity)], nameHash: identity.nameHash, journal: journal)
        XCTAssertEqual(decided, .skip(.deletedRemotely, remoteLinkID: nil))
    }

    /// The video of a Live Photo follows the person's Back up again of its main photo; without that choice its mark
    /// keeps the wait.
    func testARelatedResourceFollowsTheChoiceOfItsMainPhoto() async throws {
        let video = photo(.livePairedVideo, filename: "IMG_1.MOV", mainRemoteLinkID: "new-main")
        let identity = try await identity(of: video)
        checker.remoteItemsByNameHash[identity.nameHash] = [mark(identity)]
        await assertCheckFails(pipeline(journal: journal), video)

        let main = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-1")
        try journal.backUpAgain(revision: UploadBackupRevision(rawValue: revision.rawValue + 1), for: main)
        await assertCheckFails(pipeline(journal: journal), video)

        try journal.backUpAgain(revision: revision, for: main)
        let decided = try await decision(
            of: video, rows: [mark(identity)], nameHash: identity.nameHash, journal: journal)
        XCTAssertEqual(decided, .upload)
    }

    // MARK: Answer shapes and sources that keep their decision

    /// A row without a link that carries a client identity is no mark: the photo waits for the copy.
    func testARowWithoutALinkButWithAClientIdentityWaits() async throws {
        let d = photo()
        let identity = try await identity(of: d)
        checker.remoteItemsByNameHash[identity.nameHash] = [mark(identity, clientUID: "other-device")]
        await assertCheckFails(pipeline(journal: journal), d)
    }

    /// An active row without a link is no mark: it parks as before.
    func testAnActiveRowWithoutALinkParks() async throws {
        let d = photo()
        let identity = try await identity(of: d)
        let decided = try await decision(
            of: d, rows: [mark(identity, state: .active)], nameHash: identity.nameHash, journal: journal)
        XCTAssertEqual(decided, .skip(.inconsistentRemoteState, remoteLinkID: nil))
    }

    /// A trashed row without a link is no mark: it stays the person's deletion in the trash, also next to a mark.
    func testATrashedRowWithoutALinkStaysTrash() async throws {
        let d = photo()
        let identity = try await identity(of: d)
        let trashed = mark(identity, state: .trashed)
        for rows in [[trashed], [trashed, mark(identity)], [mark(identity), trashed]] {
            let decided = try await decision(of: d, rows: rows, nameHash: identity.nameHash, journal: journal)
            XCTAssertEqual(decided, .skip(.trashedDuplicate, remoteLinkID: nil))
        }
    }

    /// A row with a link but without LinkState keeps its state read: an unproven read and a failed read wait for the
    /// copy, also next to a mark.
    func testALinkedRowWithoutAStateKeepsWaitingForItsRead() async throws {
        let d = photo()
        let identity = try await identity(of: d)
        for rows in [[mark(identity, link: "copy")], [mark(identity), mark(identity, link: "copy")]] {
            checker.remoteItemsByNameHash[identity.nameHash] = rows
            checker.linkVisibilityError = nil
            checker.linkVisibilityByID["copy"] = RemoteLinkVisibility(
                isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true,
                isExplicitDraft: true)
            await assertCheckFails(pipeline(journal: journal), d)

            checker.linkVisibilityError = UploadError.backend("unexpected answer")
            await assertCheckFails(pipeline(journal: journal), d)
        }
    }

    /// A mark next to a proven active copy leaves the decision to that copy: the photo is backed up, no question.
    func testAMarkNextToAProvenCopySettlesAsBackedUp() async throws {
        let d = photo()
        let identity = try await identity(of: d)
        checker.linkVisibilityByID["copy"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        let decided = try await decision(
            of: d, rows: [mark(identity), mark(identity, link: "copy", state: .active)], nameHash: identity.nameHash,
            journal: journal)
        XCTAssertEqual(decided, .skip(.activeDuplicate, remoteLinkID: "copy"))
    }

    /// A row without a link of the same name but other bytes is another photo: the photo uploads without a question.
    func testAnUnlinkedRowWithOtherBytesIsAnotherPhoto() async throws {
        let d = photo()
        let identity = try await identity(of: d)
        let decided = try await decision(
            of: d, rows: [mark(identity, contentHash: "ch(other-bytes)")], nameHash: identity.nameHash,
            journal: journal)
        XCTAssertEqual(decided, .upload)
    }

    /// A source without a place for the person's choice keeps the wait: a folder file, and a pipeline without the
    /// replacement journal.
    func testAMarkWithoutAPlaceForTheChoiceKeepsTheWait() async throws {
        let file = photo(kind: .fileURL)
        let fileIdentity = try await identity(of: file)
        checker.remoteItemsByNameHash[fileIdentity.nameHash] = [mark(fileIdentity)]
        await assertCheckFails(pipeline(journal: journal), file)

        // The same name and bytes in the library, checked by a pipeline without the journal.
        await assertCheckFails(pipeline(), photo())
    }
}
