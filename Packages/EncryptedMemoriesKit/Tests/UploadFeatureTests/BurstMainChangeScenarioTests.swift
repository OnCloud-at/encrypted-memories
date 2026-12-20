import AlbumSyncCore
import CryptoKit
import Foundation
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import UploadCore

/// A series that Proton holds keeps its one stack when the person changes its main photo on the device (#1716).
///
/// Proton has no write that moves the related files of a series to another main photo. The frames of a backed-up
/// series are related files of the earlier main photo, and the new main photo is one of them. The backup therefore
/// keeps that stack: the new main photo counts as backed up through the earlier main photo, and each frame through its
/// copy in the stack. Nothing uploads, and nothing in Proton moves or leaves.
///
/// Each test runs the real catalog scan, runner, pipeline and SQLite stores against the scenario server, and counts
/// the uploads that reach it.
final class BurstMainChangeScenarioTests: XCTestCase {
    private let frames = ["s-1", "s-2", "s-3", "s-4"]

    // MARK: Main photo changes

    func testNewPickOfABackedUpSeriesUploadsNothing() async throws {
        let harness = try await backedUpSeries()
        defer { try? harness.cleanup() }
        let uploads = harness.server.uploadRequestCount

        harness.library.pick("s-3")
        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount, uploads, "a new pick uploads no frame again")
        try assertOneStack(harness, main: "s-3")
        let record = try XCTUnwrap(harness.identities.record(for: source("s-3")))
        XCTAssertEqual(record.outcome, UploadIdentityManifestStore.Outcome.seriesStack.rawValue)
        XCTAssertEqual(record.remoteLinkID, stackLink(harness)?.linkID)
    }

    /// In a series of two photos, the earlier main photo is the only other frame: it alone proves the stack.
    func testNewPickOfATwoPhotoSeriesUploadsNothing() async throws {
        let harness = try EditScenarioHarness()
        defer { try? harness.cleanup() }
        harness.library.addSeries("S", identifiers: ["s-1", "s-2"], representative: "s-1")
        try await scanAndRun(harness)
        let uploads = harness.server.uploadRequestCount

        harness.library.pick("s-2")
        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount, uploads)
        try assertOneStack(harness, main: "s-2", frames: ["s-1", "s-2"])
    }

    func testRemovedPickCannotSettleAgainstTheEarlierMainAfterPriming() async throws {
        try await assertRemovedPickDoesNotSettle(failPriming: false)
    }

    func testRemovedPickCannotSettleAgainstTheEarlierMainAfterFailedPriming() async throws {
        try await assertRemovedPickDoesNotSettle(failPriming: true)
    }

    private func assertRemovedPickDoesNotSettle(failPriming: Bool) async throws {
        let harness = try EditScenarioHarness()
        defer { try? harness.cleanup() }
        harness.library.addSeries("S", identifiers: ["s-1", "s-2"], representative: "s-1")
        try await scanAndRun(harness)
        let stack = try XCTUnwrap(stackLink(harness))
        let member = try XCTUnwrap(harness.server.links.first { $0.mainLinkID == stack.linkID })

        harness.library.pick("s-2")
        _ = try await harness.fullRescan()
        try harness.relaunch()
        let candidate = try harness.library.candidate("s-2")
        let entry = try XCTUnwrap(
            harness.queue.entry(for: candidate.snapshot.source, revision: candidate.snapshot.revision))
        let server = harness.server
        let memberUID = member.uid
        if failPriming { server.failNextNameLookup() }
        server.afterNextVisibilityRead { server.personTrash(memberUID) }

        let pass = harness.startPass()
        _ = await pass.value

        let row = try XCTUnwrap(harness.queue.entry(for: entry.source, revision: entry.revision))
        XCTAssertEqual(server.links.first { $0.uid == memberUID }?.state, .trashed)
        XCTAssertFalse(row.state.isBackedUp)
    }

    /// Album sync finds the stack for the new main photo of the series and adds it to the album, without an upload.
    func testAlbumSyncAddsTheStackForTheNewMainPhoto() async throws {
        let harness = try await backedUpSeries()
        defer { try? harness.cleanup() }
        harness.library.pick("s-3")
        try await scanAndRun(harness)
        let stack = try XCTUnwrap(stackLink(harness))
        let uploads = harness.server.uploadRequestCount

        let report = try await harness.syncAlbum(["s-3"], backup: EditScenarioAlbumBackup(device: harness))

        XCTAssertEqual(report.attached, 1)
        XCTAssertEqual(report.unattachable, 0)
        let members = try await harness.server.childMainLinkIDs(albumID: "own-album")
        XCTAssertEqual(members, [stack.linkID])
        XCTAssertEqual(harness.server.uploadRequestCount, uploads)
    }

    /// A role read that fails once in the check does not upload a second stack: the state read of the row learns the
    /// role, and the content check finds the stack.
    func testFailedRoleReadStillFindsTheStack() async throws {
        let harness = try await backedUpSeries()
        defer { try? harness.cleanup() }
        let stack = try XCTUnwrap(stackLink(harness))
        harness.library.pick("s-3")
        _ = try await harness.fullRescan()
        try harness.relaunch()
        let candidate = try harness.library.candidate("s-3")
        let entry = try XCTUnwrap(
            harness.queue.entry(for: candidate.snapshot.source, revision: candidate.snapshot.revision))

        harness.server.failNextVisibilityReads(1)
        let decision = try await harness.primaryDecision(for: entry)

        XCTAssertEqual(decision, .skip(.activeDuplicate, remoteLinkID: stack.linkID))
    }

    func testRemovedPickOfABackedUpSeriesUploadsNothing() async throws {
        let harness = try await backedUpSeries(pick: "s-2")
        defer { try? harness.cleanup() }
        let uploads = harness.server.uploadRequestCount

        harness.library.pick("s-2", false)
        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount, uploads, "a removed pick uploads no frame again")
        try assertOneStack(harness, main: "s-1")
    }

    func testDeletedMainOfABackedUpSeriesUploadsNothing() async throws {
        let harness = try await backedUpSeries()
        defer { try? harness.cleanup() }
        let uploads = harness.server.uploadRequestCount

        harness.library.delete("s-1")
        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount, uploads, "a deleted main photo uploads no frame again")
        try assertOneStack(harness, main: "s-2", deleted: ["s-1"])
    }

    /// A pick, its removal and a pick again: each change keeps the same stack.
    func testRepeatedMainChangesKeepTheStack() async throws {
        let harness = try await backedUpSeries()
        defer { try? harness.cleanup() }
        let uploads = harness.server.uploadRequestCount

        harness.library.pick("s-3")
        try await scanAndRun(harness)
        harness.library.pick("s-3", false)
        try await scanAndRun(harness)
        harness.library.pick("s-4")
        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount, uploads)
        try assertOneStack(harness, main: "s-4")
    }

    /// Another device or an earlier build uploaded the pick as a photo of its own, with the same name and bytes, before
    /// the series. When the pick becomes the main photo, the stack wins: nothing uploads, and that photo stays as it is.
    func testStackWinsOverAnEarlierStandaloneCopyWithTheSameNameAndBytes() async throws {
        let harness = try EditScenarioHarness()
        defer { try? harness.cleanup() }
        let standalone = harness.server.seedLink(digest: Data(Insecure.SHA1.hash(data: Data("original-s-3".utf8))))
        harness.server.rename(standalone, to: "IMG_S_3.HEIC")
        harness.library.addSeries("S", identifiers: frames, representative: "s-1")
        try await scanAndRun(harness)
        try assertOneStack(harness, main: "s-1", standalone: [standalone.nodeID])
        let uploads = harness.server.uploadRequestCount

        harness.library.pick("s-3")
        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount, uploads, "a new pick uploads no frame again")
        try assertOneStack(harness, main: "s-3", standalone: [standalone.nodeID])
        XCTAssertEqual(harness.server.links.first { $0.linkID == standalone.nodeID }?.state, .active)
    }

    // MARK: Unchanged behavior

    /// Proton holds the bytes of the series' main photo only as the related file of another photo, here the original
    /// under an edited copy. That photo holds no frame of the series, so it is no stack: the series uploads as its own.
    func testRelatedFileOfAnotherPhotoIsNoStack() async throws {
        let harness = try EditScenarioHarness()
        defer { try? harness.cleanup() }
        let edited = harness.server.seedLink(digest: Data(Insecure.SHA1.hash(data: Data("edited-copy".utf8))))
        let original = harness.server.seedLink(
            digest: Data(Insecure.SHA1.hash(data: Data("original-s-3".utf8))), main: edited)
        harness.server.rename(original, to: "IMG_S_3.HEIC")
        harness.library.addSeries("S", identifiers: frames, representative: "s-1")
        harness.library.pick("s-3")
        let uploads = harness.server.uploadRequestCount

        try await scanAndRun(harness)

        // The plain photo of the harness and the four photos of the series.
        XCTAssertEqual(harness.server.uploadRequestCount - uploads, 5)
        try assertOneStack(harness, main: "s-3")
        XCTAssertTrue(harness.server.links.filter { $0.mainLinkID == edited.nodeID }.map(\.linkID) == [original.nodeID])
    }

    /// A series that Proton does not hold uploads its main photo and every frame, as before.
    func testSeriesThatWasNeverBackedUpUploadsEveryFrame() async throws {
        let harness = try EditScenarioHarness()
        defer { try? harness.cleanup() }
        harness.library.addSeries("S", identifiers: frames, representative: "s-1")
        let uploads = harness.server.uploadRequestCount

        try await scanAndRun(harness)

        // The plain photo of the harness and the four photos of the series.
        XCTAssertEqual(harness.server.uploadRequestCount - uploads, 5)
        try assertOneStack(harness, main: "s-1")
    }

    /// A series that Proton does not hold uploads every frame also after its main photo changed before the backup.
    func testSeriesWithAChangedMainThatWasNeverBackedUpUploadsEveryFrame() async throws {
        let harness = try EditScenarioHarness()
        defer { try? harness.cleanup() }
        harness.library.addSeries("S", identifiers: frames, representative: "s-1")
        harness.library.pick("s-3")
        let uploads = harness.server.uploadRequestCount

        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount - uploads, 5)
        try assertOneStack(harness, main: "s-3")
    }

    /// The pick of a backed-up series that the person keeps as a photo of its own leaves the series. Its bytes are only
    /// a hidden frame in Proton, so it uploads as its own photo, like every other photo whose bytes Proton holds only
    /// as a related file. The earlier main photo that it counted through while it was the main of its series proves
    /// nothing for it now.
    func testKeptPickOfAChangedSeriesUploadsAsItsOwnPhoto() async throws {
        let harness = try await backedUpSeries()
        defer { try? harness.cleanup() }
        harness.library.pick("s-3")
        try await scanAndRun(harness)
        let uploads = harness.server.uploadRequestCount

        harness.library.keepOnlyPick("s-3")
        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount - uploads, 1, "the kept pick uploads once, as its own photo")
        let ownMain = harness.server.links.filter {
            $0.mainLinkID == nil && $0.state == .active && $0.contentHash == contentHash(of: "s-3")
        }
        XCTAssertEqual(ownMain.count, 1, "the kept pick is a main photo of its own in Proton")
        XCTAssertEqual(
            try XCTUnwrap(harness.identities.record(for: source("s-3"))).remoteLinkID, ownMain.first?.linkID)
    }

    /// A plain photo with the bytes of a frame of a changed series still uploads as its own photo: only the main photo
    /// of the series counts through the main photo of the stack.
    func testPlainPhotoWithTheBytesOfAFrameStillUploads() async throws {
        let harness = try await backedUpSeries()
        defer { try? harness.cleanup() }
        harness.library.pick("s-3")
        try await scanAndRun(harness)
        let uploads = harness.server.uploadRequestCount

        harness.library.add("copy-of-s-3", basename: "COPY", original: Data("original-s-3".utf8))
        try await scanAndRun(harness)

        XCTAssertEqual(harness.server.uploadRequestCount - uploads, 1)
        let mains = harness.server.links.filter {
            $0.mainLinkID == nil && $0.state == .active && $0.contentHash == contentHash(of: "s-3")
        }
        XCTAssertEqual(mains.count, 1, "the copy is a main photo of its own")
    }

    // MARK: Helpers

    /// A harness whose series of four photos Proton holds as one main photo with three related files.
    private func backedUpSeries(pick: String? = nil) async throws -> EditScenarioHarness {
        let harness = try EditScenarioHarness()
        do {
            harness.library.addSeries("S", identifiers: frames, representative: "s-1")
            if let pick { harness.library.pick(pick) }
            try await scanAndRun(harness)
            try assertOneStack(harness, main: pick ?? "s-1")
            return harness
        } catch {
            try? harness.cleanup()
            throw error
        }
    }

    private func scanAndRun(
        _ harness: EditScenarioHarness, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        _ = try await harness.fullRescan()
        await harness.pass(file: file, line: line)
        let summary = try XCTUnwrap(harness.queue.summary())
        XCTAssertEqual(
            summary.waiting + summary.active + summary.blocked + summary.failed, 0, "the queue drains",
            file: file, line: line)
    }

    /// The one active main photo that holds the bytes of a frame of the series.
    private func stackLink(_ harness: EditScenarioHarness) -> EditScenarioServer.Link? {
        let seriesHashes = Set(frames.map(contentHash(of:)))
        return harness.server.links.first {
            $0.state == .active && $0.mainLinkID == nil && seriesHashes.contains($0.contentHash)
        }
    }

    private func source(_ identifier: String) -> UploadSourceIdentity {
        UploadSourceIdentity(kind: .photoLibraryAsset, identifier: identifier)
    }

    private func contentHash(of identifier: String) -> String {
        EditScenarioServer.contentHash(Data(Insecure.SHA1.hash(data: Data("original-\(identifier)".utf8))))
    }

    /// Proton holds the series as exactly one active stack: one main photo holds the bytes of one frame, and each other
    /// frame that the device still holds or held is an active related file of it. The main photo of the device's
    /// series is backed up locally.
    private func assertOneStack(
        _ harness: EditScenarioHarness, main: String, deleted: Set<String> = [], standalone: Set<String> = [],
        frames: [String]? = nil, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let frames = frames ?? self.frames
        let links = harness.server.links.filter { $0.state == .active }
        let seriesHashes = Set(frames.map(contentHash(of:)))
        let stacks = links.filter {
            $0.mainLinkID == nil && seriesHashes.contains($0.contentHash) && !standalone.contains($0.linkID)
        }
        XCTAssertEqual(
            stacks.count, 1, "one main photo holds the series: \(stacks.map(\.linkID))", file: file, line: line)
        guard let stack = stacks.first else { return }
        let held = Set([stack.contentHash]).union(
            links.filter { $0.mainLinkID == stack.linkID }.map(\.contentHash))
        XCTAssertEqual(held, seriesHashes, "every frame is in the stack", file: file, line: line)
        XCTAssertEqual(
            links.filter { $0.mainLinkID == stack.linkID }.count, frames.count - 1, "no frame is in the stack twice",
            file: file, line: line)
        let mainCandidate = try harness.library.candidate(main)
        let state = queueEntryForTesting(
            in: harness.queue, source: mainCandidate.snapshot.source, revision: mainCandidate.snapshot.revision)?.state
        XCTAssertTrue(
            state == .completed || state == .alreadyBackedUp,
            "the main photo of the device's series is backed up: \(String(describing: state))", file: file, line: line)
        for frame in frames where frame != main && !deleted.contains(frame) {
            XCTAssertNil(
                PhotoBackupAssetPlanner.exportPlan(for: try harness.library.plannedInfo(frame)),
                "\(frame) is a frame of the main photo and has no backup of its own", file: file, line: line)
        }
    }
}
