import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// A secondary resource (the video of a Live Photo) settles as already saved only through a file that belongs to
/// the Live Photo's main photo. A same-name or same-bytes main file of another photo proves nothing.
final class LivePhotoVideoProofPipelineTests: XCTestCase {
    private var store: FakeIdentityStore!
    private var hasher: FakeHasher!
    private var checker: FakeChecker!
    private var pipeline: UploadDedupePipeline!

    override func setUp() {
        super.setUp()
        store = FakeIdentityStore()
        hasher = FakeHasher()
        checker = FakeChecker()
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
    }

    private let videoPath = "/photos/IMG_1.MOV"

    private func video(
        mainLinkID: String = "live-main", replacesEarlierUpload: Bool = false
    ) -> UploadResourceDescriptor {
        UploadResourceDescriptor(
            source: .file(URL(fileURLWithPath: "/photos/IMG_1.HEIC"), resource: .livePairedVideo),
            fileURL: URL(fileURLWithPath: videoPath), filename: "IMG_1.MOV", fileSize: 1000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000), mainRemoteLinkID: mainLinkID,
            requiresRelatedMatch: replacesEarlierUpload)
    }

    private func sha1Hex(seed: String) -> String {
        var digest = Data(repeating: 0, count: 20)
        for (i, byte) in seed.utf8.enumerated() { digest[i % 20] ^= byte }
        return UploadContentSHA1.hexString(digest: digest)
    }

    private var videoContentHash: String { "ch(\(sha1Hex(seed: videoPath)))" }

    private func activeRow(_ linkID: String, name: String = "IMG_1.MOV") -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: "nh(\(name))", contentHash: videoContentHash, linkState: .active, linkID: linkID)
    }

    private func trashedRow(_ linkID: String) -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: "nh(IMG_1.MOV)", contentHash: videoContentHash, linkState: .trashed, linkID: linkID)
    }

    private func foreignDraft() -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: "nh(IMG_1.MOV)", contentHash: nil, linkState: .draft, linkID: "foreign-draft",
            clientUID: "another-installation")
    }

    // MARK: - Reproduction of issue 562: an unrelated main file settles the video

    func testAnUnrelatedMainFileWithTheSameNameAndBytesDoesNotSettleTheVideo() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("standalone-video")]
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload, "the video uploads under the Live Photo")
    }

    func testAnUnrelatedMainFileNextToAForeignDraftKeepsTheVideoBlocked() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("standalone-video"), foreignDraft()]
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: "foreign-draft"))
    }

    func testAnUnrelatedMainFileUnderAnotherNameDoesNotSettleTheVideo() async throws {
        checker.remoteItemsByContentHash[videoContentHash] = activeRow("other-name", name: "OTHER.MOV")
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload, "the video uploads under the Live Photo")
    }

    func testTheManifestRowOfAnUnrelatedMainFileDoesNotSettleTheVideo() async throws {
        hasher.contentSeeds[videoPath] = "shared-bytes"
        let sha1 = sha1Hex(seed: "shared-bytes")
        store.upsert(
            UploadIdentityRecord(
                source: .file(URL(fileURLWithPath: "/videos/clip.MOV"), resource: .primary),
                filename: "clip.MOV", correctedName: "clip.MOV", fileSize: 1000,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000), sha1Hex: sha1,
                nameHash: "nh(clip.MOV)", contentHash: "ch(\(sha1))", hashKeyEpoch: checker.epoch,
                remoteVolumeID: "vol", remoteLinkID: "standalone-video",
                outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue, updatedAt: Date()))
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload, "an unrelated manifest row proves nothing")
    }

    func testTheExactLookupFallbackNeverSettlesTheVideoWithAnUnrelatedMainFile() async throws {
        checker.findError = UploadError.backend("duplicates endpoint down")
        checker.exactActiveDuplicates = [PhotoUID(volumeID: "vol", nodeID: "standalone-video")]
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        do {
            let result = try await pipeline.resolve(video())
            XCTFail("the unrelated main file settled the video: \(result.decision)")
        } catch {
            // The lookup failed and nothing related proves the video, so the item fails like any failed lookup.
            XCTAssertEqual(
                (error as? UploadError)?.localizedDescription,
                UploadError.backend("duplicates endpoint down").localizedDescription,
                "the original lookup error reaches the caller")
        }
    }

    func testAFailedRoleReadFailsClosedForACopyWithTheSameBytes() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("standalone-video")]
        checker.linkVisibilityError = UploadError.backend("link roles unavailable")

        do {
            let result = try await pipeline.resolve(video())
            XCTFail("a failed read must not decide the video: \(result.decision)")
        } catch {
            XCTAssertEqual(
                (error as? UploadError)?.localizedDescription,
                UploadError.backend("link roles unavailable").localizedDescription, "the read error reaches the caller")
        }
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
        try await assertTheClaimsOfTheVideoAreReleased()
    }

    func testACopyThatTheRoleAnswerLeavesOutFailsTheCheck() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("own-video")]
        checker.linkVisibilityByID["own-video"] = .some(nil)

        do {
            let result = try await pipeline.resolve(video())
            XCTFail("an unanswered copy must not decide the video: \(result.decision)")
        } catch {}
        try await assertTheClaimsOfTheVideoAreReleased()
    }

    func testARoleAnswerWithoutThePhotoStateFailsTheCheck() async throws {
        // The answer names no main photo because the server left out the photo state, not because the copy is a
        // main photo of its own. The own copy must not count as unrelated.
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("own-video")]
        checker.linkVisibilityByID["own-video"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false)

        do {
            let result = try await pipeline.resolve(video())
            XCTFail("an answer without the photo state must not decide the video: \(result.decision)")
        } catch {}
        try await assertTheClaimsOfTheVideoAreReleased()
    }

    func testAnActiveCopyWithoutALinkStaysAnInconsistentAnswer() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.MOV)", contentHash: videoContentHash, linkState: .active, linkID: nil)
        ]

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.inconsistentRemoteState, remoteLinkID: nil))
    }

    /// A second check of the same bytes finishes: the failed check released its content and name claims.
    private func assertTheClaimsOfTheVideoAreReleased() async throws {
        checker.linkVisibilityError = nil
        checker.linkVisibilityByID = [:]
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = []
        await pipeline.invalidateCachedRemoteState()
        let finished = expectation(description: "a second check of the same bytes finishes")
        let pipeline = self.pipeline!
        let descriptor = video()
        Task {
            if (try? await pipeline.resolve(descriptor))?.decision == .upload { finished.fulfill() }
        }
        await fulfillment(of: [finished], timeout: 10)
    }

    func testTheVideoOfAnotherLivePhotoWithTheSameBytesDoesNotSettleTheVideo() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("other-live-video")]
        checker.relatedLinkIDsByMainLinkID["other-main"] = ["other-live-video"]

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload, "a copy under another main photo proves nothing")
    }

    func testAVideoWhoseMainPhotoIsInTheTrashIsProvenByTheRoleOfItsCopy() async throws {
        // The server refuses the related list of a main photo in the trash. The copy still names its main photo.
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("old-video")]
        checker.relatedLinkIDsByMainLinkID["trashed-main"] = ["old-video"]
        checker.relatedLookupError = UploadError.backend("Related photos of the main photo are unavailable")

        let result = try await pipeline.resolve(video(mainLinkID: "trashed-main"))

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "old-video"))
        XCTAssertTrue(checker.relatedLookups.isEmpty, "no list of a main photo that may be in the trash")
    }

    // MARK: - The related lookup runs only when it can change the decision

    func testAnActiveFileWithTheSameNameAndOtherBytesAsksNoRelatedLookup() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.MOV)", contentHash: "ch(other-bytes)", linkState: .active, linkID: "other-video")
        ]
        checker.relatedLookupError = UploadError.backend("related photos unavailable")
        checker.linkVisibilityError = UploadError.backend("link roles unavailable")

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload, "a camera counter that repeats is another photo")
        XCTAssertTrue(checker.relatedLookups.isEmpty, "the answer could not change the decision")
        XCTAssertEqual(checker.linkVisibilityCallCount, 0, "the answer could not change the decision")
    }

    // MARK: - Controls that hold before and after the fix

    func testACopyUnderTheLivePhotosMainPhotoStillSettlesTheVideo() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("video-link")]
        checker.relatedLinkIDsByMainLinkID["live-main"] = ["video-link"]

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "video-link"))
    }

    func testATrashedFileOfAnotherPhotoIsNoDeletionOfTheVideo() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("trashed-video")]
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload, "the person did not delete this Live Photo")
    }

    func testATrashedCopyOfTheSameLivePhotoStaysTheDeletionByThePerson() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("own-trashed-video")]
        checker.relatedLinkIDsByMainLinkID["live-main"] = ["own-trashed-video"]

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "own-trashed-video"))
    }

    func testATrashedFileWithoutAStatedRoleDoesNotProveDeletion() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("trashed-video")]
        checker.linkVisibilityByID["trashed-video"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitPhotoState: false)

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload)
    }

    func testATrashedCopyWithAStatedRoleUnderThisLivePhotoStillProvesDeletion() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("own-trashed-video")]
        checker.linkVisibilityByID["own-trashed-video"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: "live-main", hasExplicitPhotoState: true)

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "own-trashed-video"))
        XCTAssertEqual(store.record(for: video().source)?.outcome, "duplicateTrashed")
        XCTAssertTrue(checker.relatedLookups.isEmpty)
    }

    func testATrashedCopyOmittedFromTheRoleAnswerDoesNotProveDeletion() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("trashed-video")]
        checker.linkVisibilityByID["trashed-video"] = .some(nil)

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload)
        XCTAssertNil(store.record(for: video().source)?.outcome)
    }

    func testATrashedContentMatchWithoutAStatedRoleDoesNotProveDeletion() async throws {
        checker.remoteItemsByContentHash[videoContentHash] = trashedRow("trashed-video")
        checker.linkVisibilityByID["trashed-video"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: "live-main", hasExplicitPhotoState: false)

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload)
        XCTAssertEqual(checker.contentFindCallCount, 1)
        XCTAssertNil(store.record(for: video().source)?.outcome)
    }

    func testATrashedCopyWithoutAStatedRoleLeavesAForeignDraftProtected() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("trashed-video"), foreignDraft()]
        checker.linkVisibilityByID["trashed-video"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitPhotoState: false)

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: "foreign-draft"))
        XCTAssertEqual(checker.contentFindCallCount, 0)
        XCTAssertNil(store.record(for: video().source)?.outcome)
    }

    func testAnActiveCopyWithoutAStatedRoleKeepsTheExistingError() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("own-video")]
        checker.linkVisibilityByID["own-video"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false)

        do {
            let result = try await pipeline.resolve(video())
            XCTFail("an active copy without a stated role must fail: \(result.decision)")
        } catch let error as UploadError {
            XCTAssertEqual(error, .internalFailure(.copyRoleUnavailable))
        }
        XCTAssertNil(store.record(for: video().source)?.outcome)
        try await assertTheClaimsOfTheVideoAreReleased()
    }

    func testATrashedFileWithoutAStatedRoleDoesNotHideTheOwnActiveCopy() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("own-video"), trashedRow("trashed-video")]
        checker.relatedLinkIDsByMainLinkID["live-main"] = ["own-video"]
        checker.linkVisibilityByID["trashed-video"] = .some(nil)

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "own-video"))
    }

    func testTheTrashedVideoOfAnotherLivePhotoIsNoDeletionOfTheVideo() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("other-trashed-video")]
        checker.relatedLinkIDsByMainLinkID["other-main"] = ["other-trashed-video"]

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload, "a trashed copy under another main photo says nothing about this one")
    }

    func testAnUnrelatedTrashedFileNextToAForeignDraftLetsTheDraftDecide() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("trashed-video"), foreignDraft()]
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: "foreign-draft"))
    }

    func testALinkListedActiveAndTrashedNeedsAStatedRoleLikeAnActiveCopy() async throws {
        let rows = [activeRow("twin-video"), trashedRow("twin-video")]
        // Stated role under this Live Photo: the copy settles.
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = rows
        checker.relatedLinkIDsByMainLinkID["live-main"] = ["twin-video"]
        var result = try await pipeline.resolve(video())
        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "twin-video"))

        // Stated role under another photo: neither row decides.
        let other = UploadDedupePipeline(store: FakeIdentityStore(), hasher: hasher, checker: checker)
        checker.relatedLinkIDsByMainLinkID = ["other-main": ["twin-video"]]
        result = try await other.resolve(video())
        XCTAssertEqual(result.decision, .upload)
        await other.uploadDidFail(video())

        // Unstated role: the active row needs a role, so the check fails instead of keeping the trashed meaning.
        let unstated = UploadDedupePipeline(store: FakeIdentityStore(), hasher: hasher, checker: checker)
        checker.linkVisibilityByID["twin-video"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false)
        do {
            let decision = try await unstated.resolve(video()).decision
            XCTFail("a link that a row lists as active needs a stated role: \(decision)")
        } catch {}
    }

    func testAFailedRoleReadForAnOnlyTrashedCopyFailsTheCheckAndReleasesIt() async throws {
        // A trashed copy now needs its role read. A failed read leaves the video for a later try, not a wrong skip.
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [trashedRow("trashed-video")]
        checker.linkVisibilityError = UploadError.backend("link roles unavailable")

        do {
            let result = try await pipeline.resolve(video())
            XCTFail("a failed read must not decide the video: \(result.decision)")
        } catch {
            XCTAssertEqual(
                (error as? UploadError)?.localizedDescription,
                UploadError.backend("link roles unavailable").localizedDescription)
        }
        try await assertTheClaimsOfTheVideoAreReleased()
    }

    func testATrashedCopyWithoutALinkKeepsItsMeaning() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.MOV)", contentHash: videoContentHash, linkState: .trashed, linkID: nil)
        ]

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: nil))
    }

    func testUnrelatedActiveAndTrashedFilesLeaveTheVideoToUpload() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("standalone-video"), trashedRow("trashed-video")]
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload)
    }

    func testAMissingStateStaysUnknownWhenItsRoleCannotBeRead() async throws {
        // Missing State does not prove deletion, even when its role cannot be read. One bounded state
        // read checks it; the unproven answer keeps the video waiting, never uploading (#1609, #1627).
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.MOV)", contentHash: videoContentHash, linkState: nil, linkID: "deleted-video")
        ]

        // The complete read leaves the link out. That proves nothing, so the video waits (#1627).
        await assertTheVideoWaits()
        XCTAssertEqual(checker.linkVisibilityCallCount, 1, "the unknown state is checked by one bounded read")
    }

    // MARK: - A copy whose state the duplicate answer left out (#1627)

    private func statelessRow(_ linkID: String) -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: "nh(IMG_1.MOV)", contentHash: videoContentHash, linkState: nil, linkID: linkID)
    }

    /// Expects the check to end with `failure` and to record nothing: by default the wait for a copy that is not final.
    private func assertTheVideoWaits(
        _ descriptor: UploadResourceDescriptor? = nil, failure: UploadError.InternalFailure = .remoteCopyNotFinal,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        await assertCheckFails(pipeline, descriptor ?? video(), with: failure, file: file, line: line)
        XCTAssertNil(store.record(for: (descriptor ?? video()).source)?.outcome, file: file, line: line)
    }

    func testAVideoWhoseCopyAnswerOmitsTheStateWaits() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("paired")]
        checker.linkVisibilityByID["paired"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "live-main", hasExplicitState: false, hasExplicitPhotoState: true)

        await assertTheVideoWaits()
    }

    /// A final copy under another main photo never counts for this video. As for the same answer with an explicit
    /// LinkState, the row leaves the rows and the video uploads under its own main photo (#1627).
    func testAVideoWhoseCopyIsActiveUnderAnotherMainPhotoUploadsUnderItsOwnMainPhoto() async throws {
        checker.linkVisibilityByID["elsewhere"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "other-main", hasExplicitState: true, hasExplicitPhotoState: true)
        for row in [statelessRow("elsewhere"), activeRow("elsewhere")] {
            checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [row]
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

            let result = try await pipeline.resolve(video())
            await pipeline.uploadDidFail(video())

            XCTAssertEqual(result.decision, .upload, "\(String(describing: row.linkState))")
        }
        XCTAssertTrue(checker.relatedLookups.isEmpty, "a plain video never reads the list of its main photo")
    }

    func testAVideoWhoseCopyIsActiveWithoutItsPhotoStateWaits() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("roleless")]
        checker.linkVisibilityByID["roleless"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "live-main", hasExplicitState: true, hasExplicitPhotoState: false)

        await assertTheVideoWaits()
    }

    func testATrashedCopyUnderAnotherMainPhotoIsNoDeletionOfTheVideo() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("trashed-elsewhere")]
        checker.linkVisibilityByID["trashed-elsewhere"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: "other-main", hasExplicitState: true, trashTime: 1_700_000_000,
            hasExplicitPhotoState: true)

        await assertTheVideoWaits()
    }

    func testAVideoWhoseCopyIsActiveUnderItsMainPhotoSettles() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("paired")]
        checker.linkVisibilityByID["paired"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "live-main", hasExplicitState: true, hasExplicitPhotoState: true)

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "paired"))
    }

    func testATrashedCopyUnderTheVideosMainPhotoStaysTheDeletionByThePerson() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("trashed-here")]
        checker.linkVisibilityByID["trashed-here"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: "live-main", hasExplicitState: true, trashTime: 1_700_000_000,
            hasExplicitPhotoState: true)

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "trashed-here"))
    }

    private func seriesMember() -> UploadResourceDescriptor {
        UploadResourceDescriptor(
            source: .file(URL(fileURLWithPath: "/photos/IMG_1.HEIC"), resource: .burstMember(ordinal: 0)),
            fileURL: URL(fileURLWithPath: videoPath), filename: "IMG_1.MOV", fileSize: 1000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000), mainRemoteLinkID: "series-main")
    }

    /// A standalone photo with a series photo's bytes is no copy of the series photo. As the documented burst rule
    /// does for an explicit LinkState, the row leaves the rows and the member uploads as a related photo (#1627).
    func testABurstMemberWithAStandaloneActiveCopyUploadsAsARelatedPhoto() async throws {
        checker.linkVisibilityByID["standalone"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        checker.relatedLinkIDsByMainLinkID["series-main"] = []
        for row in [statelessRow("standalone"), activeRow("standalone")] {
            checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [row]
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

            let result = try await pipeline.resolve(seriesMember())
            await pipeline.uploadDidFail(seriesMember())

            XCTAssertEqual(result.decision, .upload, "\(String(describing: row.linkState))")
        }
    }

    /// A series photo whose copy is in the trash under its own main photo stays the person's deletion (#1627).
    func testABurstMemberWhoseCopyIsTrashedUnderItsMainPhotoStaysTheDeletion() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("member-trash")]
        checker.linkVisibilityByID["member-trash"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: "series-main", hasExplicitState: true, trashTime: 1_700_000_000,
            hasExplicitPhotoState: true)

        let result = try await pipeline.resolve(seriesMember())

        XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "member-trash"))
    }

    /// The video of an edit that replaces an earlier upload counts only a copy in its main photo's related list; a
    /// row without a state there settles through its read (#1627).
    func testAVideoOfAReplacingEditSettlesOnAnOmittedRowUnderItsMainPhoto() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("edit-video")]
        checker.relatedLinkIDsByMainLinkID["live-main"] = ["edit-video"]
        checker.linkVisibilityByID["edit-video"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "live-main", hasExplicitState: true, hasExplicitPhotoState: true)

        let result = try await pipeline.resolve(video(replacesEarlierUpload: true))

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "edit-video"))
    }

    /// A series photo whose copy states its own main photo settles (#1627).
    func testABurstMemberWhoseCopyIsActiveUnderItsMainPhotoSettles() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("member-copy")]
        checker.linkVisibilityByID["member-copy"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "series-main", hasExplicitState: true, hasExplicitPhotoState: true)

        let result = try await pipeline.resolve(seriesMember())

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "member-copy"))
    }

    // MARK: - The related list and the read of a copy disagree (#1657)

    /// The video of a replacing edit reads a row without LinkState also when the related list of its main photo leaves
    /// it out: the list may not name another device's unfinished upload under the main photo (#1657). The read decides
    /// as for a plain video: an unfinished copy waits, a copy under the main photo settles, a copy elsewhere leaves.
    func testAVideoOfAReplacingEditReadsARowWithoutLinkStateThatTheListLeavesOut() async throws {
        checker.relatedLinkIDsByMainLinkID["live-main"] = []
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("unlisted")]
        checker.linkVisibilityByID["unlisted"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: "live-main", hasExplicitState: true, hasExplicitPhotoState: true,
            isExplicitDraft: true)
        await assertTheVideoWaits(video(replacesEarlierUpload: true))

        checker.linkVisibilityByID["unlisted"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "live-main", hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let settled = try await pipeline.resolve(video(replacesEarlierUpload: true))
        XCTAssertEqual(settled.decision, .skip(.activeDuplicate, remoteLinkID: "unlisted"))

        store.forgetRemoteLinks(["unlisted"], of: video().source)
        checker.linkVisibilityByID["unlisted"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "other-main", hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let elsewhere = try await pipeline.resolve(video(replacesEarlierUpload: true))
        await pipeline.uploadDidFail(video(replacesEarlierUpload: true))
        XCTAssertEqual(elsewhere.decision, .upload, "the list and the read agree: the copy is not this video")
    }

    /// A row without LinkState and without a link (absent or empty) cannot be read: the video of a replacing edit waits
    /// for it, as the edited main photo does (#1657, #1673).
    func testAVideoOfAReplacingEditWaitsForARowWithoutLinkStateAndWithoutALink() async throws {
        checker.relatedLinkIDsByMainLinkID["live-main"] = []
        for link in [nil, ""] as [String?] {
            checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
                RemotePhotoDuplicate(
                    nameHash: "nh(IMG_1.MOV)", contentHash: videoContentHash, linkState: nil, linkID: link)
            ]
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

            await assertTheVideoWaits(video(replacesEarlierUpload: true))
        }
    }

    /// A burst member and the video of a replacing edit prove a copy with an explicit LinkState through the related
    /// list of their main photo. A row without LinkState is proven through the role that its read states. When the
    /// list names the copy and the read names another main photo, the two answers disagree: the row waits, so the
    /// check never uploads a second copy where the check of the explicit row settles.
    private func assertTheCopyWaitsOnDisagreement(
        _ resource: UploadResourceDescriptor, copy: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let main = try XCTUnwrap(resource.mainRemoteLinkID, file: file, line: line)
        checker.relatedLinkIDsByMainLinkID[main] = [copy]
        let standalone = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        let underAnotherMain = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "other-main", hasExplicitState: true, hasExplicitPhotoState: true)
        let conflicts = PhotoDiagnostics.shared.counter("upload.omittedStateRoleConflict")
        for state in [standalone, underAnotherMain] {
            checker.linkVisibilityByID[copy] = state
            checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow(copy)]
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

            await assertTheVideoWaits(resource, file: file, line: line)

            // The same copy with an explicit LinkState settles through the list.
            checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow(copy)]
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
            let explicit = try await pipeline.resolve(resource)
            XCTAssertEqual(explicit.decision, .skip(.activeDuplicate, remoteLinkID: copy), file: file, line: line)
            store.forgetRemoteLinks([copy], of: resource.source)
        }
        XCTAssertEqual(
            PhotoDiagnostics.shared.counter("upload.omittedStateRoleConflict"), conflicts + 2, file: file, line: line)
        XCTAssertEqual(
            PhotoDiagnostics.shared.supportSnapshot().counters["upload.omittedStateRoleConflict"], conflicts + 2,
            "the support export carries the disagreements", file: file, line: line)
    }

    func testABurstMemberWaitsWhenItsMainPhotosListAndTheReadOfItsCopyDisagree() async throws {
        try await assertTheCopyWaitsOnDisagreement(seriesMember(), copy: "member-copy")
    }

    func testAVideoOfAReplacingEditWaitsWhenItsMainPhotosListAndTheReadOfItsCopyDisagree() async throws {
        try await assertTheCopyWaitsOnDisagreement(video(replacesEarlierUpload: true), copy: "edit-video")
    }

    /// The list answers once in a check: the read of the explicit rows and the read of the row without LinkState
    /// share it.
    func testABurstMemberReadsTheListOfItsMainPhotoOnceForBothKindsOfRows() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("unfinished"), activeRow("standalone")]
        checker.relatedLinkIDsByMainLinkID["series-main"] = []
        checker.linkVisibilityByID["unfinished"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)

        let result = try await pipeline.resolve(seriesMember())
        await pipeline.uploadDidFail(seriesMember())

        XCTAssertEqual(result.decision, .upload, "neither the list nor the read names the copy under the main photo")
        XCTAssertEqual(checker.relatedLookups, ["series-main"])
    }

    /// A list that cannot be read proves nothing: the member waits like after a failed state read (#1673), and a
    /// network failure ends the check with its own error.
    func testAFailedListReadKeepsTheCopyOfABurstMemberWaiting() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("member-copy")]
        checker.linkVisibilityByID["member-copy"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        checker.relatedLookupError = UploadError.internalFailure(.relatedPhotosUnavailable)

        await assertTheVideoWaits(seriesMember())

        checker.relatedLookupError = URLError(.notConnectedToInternet)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        do {
            let retried = try await pipeline.resolve(seriesMember())
            XCTFail("a network failure decides nothing, got \(retried.decision)")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
    }

    /// A related list whose read failed is not read again in the same check: a second row that needs it waits without
    /// another request, and the failure counts once.
    func testAFailedListReadIsNotRepeatedForASecondRowInTheSameCheck() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [statelessRow("copy-a"), statelessRow("copy-b")]
        for link in ["copy-a", "copy-b"] {
            checker.linkVisibilityByID[link] = RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        }
        checker.relatedLookupError = UploadError.internalFailure(.relatedPhotosUnavailable)
        let failures = PhotoDiagnostics.shared.counter("upload.omittedStateReadFailed")

        await assertTheVideoWaits(seriesMember())

        XCTAssertEqual(checker.relatedLookups, ["series-main"], "the failed list is read once in the check")
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.omittedStateReadFailed"), failures + 1)
    }

    func testTheNameAndTheContentLookupReadTheRoleOfACopyOnce() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("standalone-video")]
        checker.remoteItemsByContentHash[videoContentHash] = activeRow("standalone-video")
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload)
        XCTAssertEqual(checker.linkVisibilityCallCount, 1, "the role of the copy is read once")
        XCTAssertTrue(checker.relatedLookups.isEmpty)
    }

    func testAVideoOfAReplacingEditReadsTheListOfItsMainPhotoOnce() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("standalone-video")]
        checker.remoteItemsByContentHash[videoContentHash] = activeRow("elsewhere", name: "OTHER.MOV")
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video(replacesEarlierUpload: true))

        XCTAssertEqual(result.decision, .upload)
        XCTAssertEqual(checker.relatedLookups, ["live-main"], "the list of the new main photo is read once")
    }

    func testAnOwnInterruptedDraftNextToAnUnrelatedCopyIsReplaced() async throws {
        let pipeline = UploadDedupePipeline(
            store: store, hasher: hasher, checker: checker, currentClientUID: "this-installation")
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            activeRow("standalone-video"),
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.MOV)", contentHash: nil, linkState: .draft, linkID: "own-draft",
                clientUID: "this-installation"),
        ]
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
    }

    func testEverySecondaryOfAMainPhotoNeedsACopyUnderThatMainPhoto() async throws {
        let resources: [UploadSourceIdentity.Resource] = [
            .livePairedVideo, .photoKit(role: "pairedVideo", ordinal: 0), .photoKit(role: "originalPhoto", ordinal: 0),
        ]
        for resource in resources {
            let store = FakeIdentityStore()
            let pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
            checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [activeRow("standalone-video")]
            checker.relatedLinkIDsByMainLinkID["live-main"] = []
            let secondary = UploadResourceDescriptor(
                source: .file(URL(fileURLWithPath: "/photos/IMG_1.HEIC"), resource: resource),
                fileURL: URL(fileURLWithPath: videoPath), filename: "IMG_1.MOV", fileSize: 1000,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000), mainRemoteLinkID: "live-main")

            let result = try await pipeline.resolve(secondary)

            XCTAssertEqual(result.decision, .upload, "\(resource)")
            await pipeline.uploadDidFail(secondary)
        }
    }

    func testAVideoOfAReplacingEditIgnoresItsTrashedCopyUnderTheEarlierPhoto() async throws {
        // The earlier copy moved to the trash with the earlier photo that the edit replaces. That is no deletion
        // by the person, so the video uploads under the edited photo.
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.MOV)", contentHash: videoContentHash, linkState: .trashed, linkID: "earlier-video")
        ]
        checker.relatedLinkIDsByMainLinkID["live-main"] = []

        let result = try await pipeline.resolve(video(replacesEarlierUpload: true))

        XCTAssertEqual(result.decision, .upload)
    }

    func testAForeignDraftAloneKeepsTheVideoBlocked() async throws {
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [foreignDraft()]

        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: "foreign-draft"))
    }

    func testTheVideoUploadsWhenNothingWithItsNameOrBytesExists() async throws {
        let result = try await pipeline.resolve(video())

        XCTAssertEqual(result.decision, .upload)
    }

    func testAMainPhotoStillAdoptsAnActiveMainPhotoWithTheSameBytes() async throws {
        let photo = UploadResourceDescriptor(
            source: .file(URL(fileURLWithPath: "/photos/IMG_2.HEIC")),
            fileURL: URL(fileURLWithPath: "/photos/IMG_2.HEIC"), filename: "IMG_2.HEIC", fileSize: 1000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000))
        let contentHash = "ch(\(sha1Hex(seed: "/photos/IMG_2.HEIC")))"
        checker.remoteItemsByNameHash["nh(IMG_2.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_2.HEIC)", contentHash: contentHash, linkState: .active, linkID: "main-photo")
        ]

        let result = try await pipeline.resolve(photo)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "main-photo"))
    }
}

/// The same defect through the backup runner: the Live Photo counts as saved, but its video has no copy under
/// the Live Photo's main photo.
final class LivePhotoVideoProofRunnerTests: XCTestCase {
    private var tempDir: URL!
    private var clock: BackupTestClock!
    private var queueStore: UploadBackupSyncQueueManifestStore!
    private var stateStore: UploadBackupStateManifestStore!
    private var preflight: UploadBackupPreflightIndex!
    private var identityStore: FakeIdentityStore!
    private var hasher: FakeHasher!
    private var checker: FakeChecker!
    private var resolver: ScriptedBackupResolver!
    private var uploader: MockUploader!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-photo-video-proof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        clock = BackupTestClock()
        queueStore = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: tempDir.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)))
        stateStore = try XCTUnwrap(
            UploadBackupStateManifestStore(url: tempDir.appendingPathComponent("backup-state.sqlite")))
        preflight = UploadBackupPreflightIndex(store: stateStore, now: { [clock] in clock!.now })
        identityStore = FakeIdentityStore()
        hasher = FakeHasher()
        checker = FakeChecker()
        resolver = ScriptedBackupResolver(defaultModified: clock.now.addingTimeInterval(-3600))
        uploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
    }

    override func tearDownWithError() throws {
        queueStore.close()
        stateStore.close()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func seedLivePhoto() -> UploadBackupSyncQueueEntry {
        let entry = UploadBackupSyncQueueEntry(
            source: .file(URL(fileURLWithPath: "/backup/live.heic")),
            revision: UploadBackupRevision(date: resolver.defaultModified),
            originalFilename: "live.heic", byteCount: 4, state: .discovered, attempts: 0,
            updatedAt: clock.now.addingTimeInterval(-60))
        queueStore.upsert(entry)
        resolver.setSecondaries(["live.mov"], for: entry.source.identifier)
        return entry
    }

    private func makeRunner() -> BackupSyncRunner {
        BackupSyncRunner(
            queue: queueStore, preflight: preflight, resolver: resolver,
            identityResolver: UploadDedupePipeline(
                store: identityStore, hasher: hasher, checker: checker, now: { [clock] in clock!.now }),
            uploader: uploader,
            tagAdder: SpyTagAdder(),
            configuration: BackupSyncRunner.Configuration(
                uploadStallTimeout: 180, uploadStallPollInterval: 5,
                retry: BackupRetryPolicy(baseDelay: 1, maxDelay: 64, maxAttempts: 4),
                throttle: BackupThrottlePolicy(baseConcurrency: 2)),
            throttleInputs: { .unconstrained }, clock: clock, now: { [clock] in clock!.now })
    }

    private func videoContentHash() -> String {
        var digest = Data(repeating: 0, count: 20)
        for (i, byte) in "/backup/live.heic#live.mov".utf8.enumerated() { digest[i % 20] ^= byte }
        return "ch(\(UploadContentSHA1.hexString(digest: digest)))"
    }

    private func unrelatedMainVideo() -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: "nh(live.mov)", contentHash: videoContentHash(), linkState: .active,
            linkID: "standalone-video")
    }

    private func foreignDraft() -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: "nh(live.mov)", contentHash: nil, linkState: .draft, linkID: "foreign-draft",
            clientUID: "another-installation")
    }

    private func state(of entry: UploadBackupSyncQueueEntry) -> UploadBackupSyncQueueState? {
        queueEntryForTesting(in: queueStore, source: entry.source, revision: entry.revision)?.state
    }

    func testAnUnrelatedMainFileDoesNotMakeTheLivePhotoCountAsSaved() async throws {
        let entry = seedLivePhoto()
        checker.remoteItemsByNameHash["nh(live.mov)"] = [unrelatedMainVideo()]
        checker.relatedLinkIDsByMainLinkID["node-live.heic"] = []

        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(
            uploader.requests.map(\.name), ["live.heic", "live.mov"],
            "state \(String(describing: state(of: entry))), backedUp \(progress.backedUp)")
        XCTAssertEqual(
            uploader.requests.last?.mainPhotoUID, testUID("live.heic"),
            "the video is attached to the Live Photo's own main photo")
        XCTAssertEqual(state(of: entry), .completed)
    }

    func testAnUnrelatedMainFileNextToAForeignDraftKeepsTheLivePhotoBlocked() async throws {
        let entry = seedLivePhoto()
        checker.remoteItemsByNameHash["nh(live.mov)"] = [unrelatedMainVideo(), foreignDraft()]
        checker.relatedLinkIDsByMainLinkID["node-live.heic"] = []

        let progress = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: entry), .blockedByDraft)
        XCTAssertEqual(progress.backedUp, 0)
        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic"])
    }

    func testTheVideoUploadsAndTheLivePhotoCompletesWhenNothingWithItsNameExists() async throws {
        let entry = seedLivePhoto()

        _ = await makeRunner().runUntilDrained()

        XCTAssertEqual(state(of: entry), .completed)
        XCTAssertEqual(uploader.requests.map(\.name), ["live.heic", "live.mov"])
    }
}
