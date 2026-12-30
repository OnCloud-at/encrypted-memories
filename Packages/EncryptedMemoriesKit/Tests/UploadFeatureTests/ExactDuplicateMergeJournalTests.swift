import Foundation
import XCTest

@testable import UploadCore

final class ExactDuplicateMergeJournalTests: XCTestCase {
    func testAChangedIntentCanOnlyReplaceAnIntentThatHasCleared() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
        let checker = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
        let move = UploadRemoteLinkMove(from: "duplicate", to: "kept", contentHash: "main-hash")
        let older = ExactDuplicateMergeIntent(
            volumeID: "volume", kept: "kept", contentHash: "main-hash", hashKeyEpoch: "epoch",
            members: [.init(link: "duplicate", moves: [move])], trashedAt: 1_720_000_000,
            successors: ["earlier-edit"])
        let replacements = [
            ExactDuplicateMergeIntent(
                volumeID: older.volumeID, kept: older.kept, contentHash: older.contentHash,
                hashKeyEpoch: older.hashKeyEpoch,
                members: older.members + [.init(link: "another-duplicate", moves: [])],
                trashedAt: older.trashedAt, successors: older.successors),
            ExactDuplicateMergeIntent(
                volumeID: older.volumeID, kept: older.kept, contentHash: older.contentHash,
                hashKeyEpoch: older.hashKeyEpoch,
                members: [
                    .init(
                        link: "duplicate",
                        moves: [move, .init(from: "related", to: "kept-related", contentHash: "related-hash")])
                ],
                trashedAt: older.trashedAt, successors: older.successors),
            ExactDuplicateMergeIntent(
                volumeID: older.volumeID, kept: older.kept, contentHash: older.contentHash,
                hashKeyEpoch: older.hashKeyEpoch, members: older.members,
                trashedAt: older.trashedAt, successors: ["later-edit"]),
        ]

        for replacement in replacements {
            XCTAssertEqual(replacement.key, older.key)
            XCTAssertEqual(replacement.trashedAt, older.trashedAt)
            XCTAssertNotEqual(replacement, older)
            XCTAssertTrue(writer.record([older]))
            XCTAssertEqual(checker.pendingMerges(), [older])
            XCTAssertFalse(writer.record([replacement]))
            XCTAssertEqual(checker.pendingMerges(), [older])
            XCTAssertTrue(checker.clear([older]))
            XCTAssertTrue(writer.record([replacement]))
            XCTAssertTrue(checker.clear([older]))

            XCTAssertEqual(
                writer.pendingMerges(), [replacement],
                "Clearing the checked record must retain a same-time replacement with a different payload")
            XCTAssertTrue(checker.clear([replacement]), "The exact current record must still clear")
            XCTAssertEqual(writer.pendingMerges(), [])
        }
    }

    // MARK: The file of the journal, as an earlier build writes and reads it

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("merge-journal-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func intent(_ kept: String, successors: [String]? = ["earlier-edit"]) -> ExactDuplicateMergeIntent {
        ExactDuplicateMergeIntent(
            volumeID: "volume", kept: kept, contentHash: "main-hash", hashKeyEpoch: "epoch",
            members: [
                .init(
                    link: "duplicate-of-\(kept)",
                    moves: [.init(from: "duplicate-of-\(kept)", to: kept, contentHash: "main-hash")])
            ],
            trashedAt: 1_720_000_000, successors: successors)
    }

    /// The JSON of `intent("kept")`, keys sorted.
    private let keptJSON = """
        {"contentHash":"main-hash","hashKeyEpoch":"epoch","kept":"kept",\
        "members":[{"link":"duplicate-of-kept","moves":[{"contentHash":"main-hash","from":"duplicate-of-kept","to":"kept"}]}],\
        "successors":["earlier-edit"],"trashedAt":1720000000,"volumeID":"volume"}
        """

    private func assertFile(
        in directory: URL, holds expected: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path),
            [ExactDuplicateMergeJournalFileStore.fileName],
            "one file", file: file, line: line)
        try assertJSONFile(
            directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName), holds: expected,
            file: file, line: line)
    }

    func testTheJournalIsOneFileThatHoldsExactlyItsEncodedIntentsInOrder() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)

        XCTAssertTrue(store.record([intent("kept")]))
        try assertFile(in: directory, holds: "[\(keptJSON)]")

        XCTAssertTrue(store.record([intent("second")]))
        XCTAssertTrue(store.clear([intent("kept")]))
        XCTAssertTrue(store.record([intent("kept", successors: nil)]))
        let expected = try XCTUnwrap(
            String(data: JSONEncoder().encode([intent("second"), intent("kept", successors: nil)]), encoding: .utf8))
        try assertFile(in: directory, holds: canonicalJSON(expected))

        XCTAssertTrue(store.clear([intent("second"), intent("kept", successors: nil)]))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path), [],
            "the last intent removes the file instead of writing an empty list")
    }

    func testAJournalFileOfAnEarlierBuildIsReadBack() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("[\(keptJSON)]".utf8).write(
            to: directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName))

        let store = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)

        XCTAssertEqual(store.pendingMerges(), [intent("kept")])
        XCTAssertEqual(store.prepareForWrites(), .ready)
    }

    /// A link names a photo only within its volume, so the evidence of one merge never stands for the other.
    func testMergesOfTwoVolumesWithTheSameLinksStayApart() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
        let own = intent("kept")
        let other = ExactDuplicateMergeIntent(
            volumeID: "other", kept: own.kept, contentHash: own.contentHash, hashKeyEpoch: own.hashKeyEpoch,
            members: own.members, trashedAt: own.trashedAt)
        XCTAssertTrue(store.record([own, other]))
        var checked = own
        checked.recoveryRequirements = [:]

        XCTAssertTrue(store.updateRecoveryEvidence(from: own, to: checked))

        XCTAssertEqual(store.pendingMerges(), [checked, other])
    }

    func testRecoveryEvidenceLivesOutsideTheVersionOneJournal() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
        let legacy = intent("kept")
        var pending = legacy
        pending.recoveryRequirements = [legacy.members[0].link: .init(tags: [91])]

        XCTAssertTrue(store.record([pending]))

        let file = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        try assertJSONFile(file, holds: "[\(keptJSON)]")
        // An earlier build can resolve and remove its version 1 record without reading the recovery evidence.
        try FileManager.default.removeItem(at: file)
        let reopened = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
        XCTAssertEqual(reopened.pendingMerges(), [pending])
    }

    // MARK: Writes through the file-system seam

    func testAFailedWriteKeepsTheFileAndReportsTheFailure() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = StorageFaultFiles()
        let store = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory, fileSystem: files)
        XCTAssertTrue(store.record([intent("kept")]))
        let file = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        let saved = try Data(contentsOf: file)

        files.watch(failing: [1, 2])
        XCTAssertFalse(store.record([intent("second")]), "a failed replacement reports the failure")
        XCTAssertFalse(store.clear([intent("kept")]), "a failed removal reports the failure")
        files.stopWatching()

        XCTAssertEqual(try Data(contentsOf: file), saved)
        XCTAssertEqual(store.pendingMerges(), [intent("kept")])
    }
}
