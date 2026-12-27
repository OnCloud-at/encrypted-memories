import Foundation
import PhotosCore
import SQLiteTestSupport
import XCTest

@testable import UploadCore

/// Records the remote writes of an edit replacement.
final class FakeEditReplacementRemote: EditReplacementRemote, @unchecked Sendable {
    private let lock = NSLock()
    var active: Set<PhotoUID> = []
    /// Photos whose state the server does not answer.
    var unreadable: Set<PhotoUID> = []
    /// Uploads that a test made. They are active until a trash moves them, as on the server.
    var uploads: (@Sendable () -> Set<PhotoUID>)?
    var favorites: Set<PhotoUID> = []
    private(set) var favoriteReads = 0
    /// The number of trash writes that fail before one succeeds.
    var trashFailures = 0
    /// Photos that another device removes while the trash write runs.
    var removedDuringTrash: Set<PhotoUID> = []
    var pauseAtTrash = false
    private(set) var trashed: [[PhotoUID]] = []
    private(set) var markedFavorite: [[PhotoUID]] = []

    var volumeID = "vol"
    func ownPhotosVolumeID() async throws -> String { volumeID }

    func activeUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID> {
        if !unreadable.isDisjoint(with: uids) { throw UploadError.backend("no answer") }
        return lock.withLock { active.union(uploads?().subtracting(trashed.joined()) ?? []).intersection(uids) }
    }

    func favoriteUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID> {
        lock.withLock {
            favoriteReads += 1
            return favorites.intersection(uids)
        }
    }

    func markFavorite(_ uids: [PhotoUID]) async throws {
        lock.withLock {
            markedFavorite.append(uids)
            favorites.formUnion(uids)
        }
    }

    func trashReplaced(
        _ uids: [PhotoUID], for feature: AppFeatureID, beforeSend: @escaping @Sendable () throws -> Void
    ) async throws {
        try lock.withLock {
            if pauseAtTrash { throw AppFeatureOffError(availability: .switchedOff) }
            try beforeSend()
            if trashFailures > 0 {
                trashFailures -= 1
                throw UploadError.backend("trash failed")
            }
            trashed.append(uids)
            active.subtract(removedDuringTrash.union(uids))
        }
    }

    var trashCalls: [[PhotoUID]] { lock.withLock { trashed } }
    var favoriteCalls: [[PhotoUID]] { lock.withLock { markedFavorite } }
}

final class FakeAlbumCarryOver: SeriesAlbumCarryOver, @unchecked Sendable {
    private let lock = NSLock()
    var memberships: [PhotoUID: [SeriesAlbumReference]] = [:]
    /// Memberships that another device adds while the first album write runs.
    var addedDuringWrite: [PhotoUID: [SeriesAlbumReference]] = [:]
    private(set) var added: [(uids: [PhotoUID], albumID: String)] = []
    var duringWrite: (() -> Void)?

    func albums(containing uid: PhotoUID) async throws -> [SeriesAlbumReference] {
        lock.withLock { memberships[uid] ?? [] }
    }

    func addPhotos(_ uids: [PhotoUID], toOwnAlbum albumID: String) async throws {
        lock.withLock {
            added.append((uids, albumID))
            for uid in uids {
                memberships[uid, default: []].append(.init(volumeID: uid.volumeID, albumID: albumID))
            }
            memberships.merge(addedDuringWrite) { $0 + $1 }
            addedDuringWrite = [:]
            duringWrite?()
        }
    }

    var addCalls: [(uids: [PhotoUID], albumID: String)] { lock.withLock { added } }
}

/// Answers album reads from a cache that missed a change of another device; only `currentAlbums` reads the server.
final class CachedAlbumCarryOver: SeriesAlbumCarryOver, @unchecked Sendable {
    private let lock = NSLock()
    private let remote: FakeEditReplacementRemote
    var cached: [PhotoUID: [SeriesAlbumReference]] = [:]
    var current: [PhotoUID: [SeriesAlbumReference]] = [:]
    private(set) var added: [(uids: [PhotoUID], albumID: String, trashCallsBefore: Int)] = []

    init(remote: FakeEditReplacementRemote) {
        self.remote = remote
    }

    func albums(containing uid: PhotoUID) async throws -> [SeriesAlbumReference] {
        lock.withLock { cached[uid] ?? [] }
    }

    func currentAlbums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        lock.withLock { Dictionary(uniqueKeysWithValues: uids.map { ($0, current[$0] ?? []) }) }
    }

    func addPhotos(_ uids: [PhotoUID], toOwnAlbum albumID: String) async throws {
        let trashCalls = remote.trashCalls.count
        lock.withLock {
            added.append((uids, albumID, trashCalls))
            for uid in uids { current[uid, default: []].append(.init(volumeID: uid.volumeID, albumID: albumID)) }
        }
    }

    var addCalls: [(uids: [PhotoUID], albumID: String, trashCallsBefore: Int)] { lock.withLock { added } }
}

final class EditReplacementTests: XCTestCase {
    private var directory: URL!
    private var journal: EditReplacementJournalFileStore!
    private var store: FakeIdentityStore!
    private var hasher: FakeHasher!
    private var checker: FakeChecker!
    private var pipeline: UploadDedupePipeline!

    private let asset = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-1")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("edit-replacement-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        store = FakeIdentityStore()
        hasher = FakeHasher()
        checker = FakeChecker()
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, replacementJournal: journal)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func digest(_ seed: String) -> Data {
        var digest = Data(repeating: 0, count: 20)
        for (index, byte) in seed.utf8.enumerated() { digest[index % 20] ^= byte }
        return digest
    }

    private func contentHash(_ seed: String) -> String {
        "ch(\(UploadContentSHA1.hexString(digest: digest(seed))))"
    }

    private func descriptor(
        _ source: UploadSourceIdentity,
        filename: String,
        bytes: String,
        mainRemoteLinkID: String? = nil,
        requiresRelatedMatch: Bool = false,
        externalIdentifier: String? = nil
    ) -> UploadResourceDescriptor {
        UploadResourceDescriptor(
            source: source,
            fileURL: URL(fileURLWithPath: "/export/\(filename)"),
            filename: filename,
            fileSize: 10,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            precomputedSHA1Digest: digest(bytes),
            mainRemoteLinkID: mainRemoteLinkID,
            requiresRelatedMatch: requiresRelatedMatch,
            externalIdentifier: externalIdentifier
        )
    }

    private func upload(_ descriptor: UploadResourceDescriptor, as linkID: String) async throws {
        let result = try await pipeline.resolve(descriptor)
        XCTAssertEqual(result.decision, .upload)
        try await pipeline.recordUploaded(
            descriptor, identity: result.identity, remoteVolumeID: "vol", remoteLinkID: linkID)
    }

    // MARK: - Journal

    func testATrashedCachedMainNeverBecomesAReplacementTarget() async throws {
        try await upload(descriptor(asset, filename: "IMG.HEIC", bytes: "original"), as: "old")
        var saved = try XCTUnwrap(store.record(for: asset))
        saved.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
        XCTAssertTrue(store.upsert(saved))
        let edited = descriptor(asset, filename: "IMG.JPG", bytes: "edited")
        let result = try await pipeline.resolve(edited)
        XCTAssertTrue(journal.entry(for: asset).superseded.isEmpty)
        XCTAssertNil(journal.entry(for: asset).backUpAgainRevision)
        if result.decision.uploadsBytes { await pipeline.uploadDidFail(edited) }
    }

    func testAnEditedPhotoKeepsItsEarlierUploadInTheJournalEvenWhenTheCheckFails() async throws {
        try await upload(descriptor(asset, filename: "IMG_1.HEIC", bytes: "original"), as: "old")

        checker.findError = UploadError.transport(code: NSURLErrorTimedOut, message: "offline")
        do {
            _ = try await pipeline.resolve(descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated"))
            XCTFail("the offline duplicate check must fail")
        } catch {}

        XCTAssertNil(store.record(for: asset)?.remoteLinkID, "the manifest record now describes the edited bytes")
        XCTAssertEqual(
            EditReplacementJournalFileStore(accountDataDirectory: directory)?.entry(for: asset).superseded,
            [PhotoUID(volumeID: "vol", nodeID: "old")],
            "the earlier photo must survive on disk before the manifest forgets it")
    }

    func testAnUnchangedPhotoWritesNoJournal() async throws {
        let original = descriptor(asset, filename: "IMG_1.HEIC", bytes: "original")
        try await upload(original, as: "old")

        let again = try await pipeline.resolve(original)

        XCTAssertEqual(again.decision, .skip(.knownFromManifest, remoteLinkID: "old"))
        XCTAssertTrue(journal.entry(for: asset).isEmpty)
    }

    func testOnlyPhotoLibraryPhotosWithAProvenEarlierUploadAreReplaced() async throws {
        // Uploaded by another client: the duplicate check proved that photo is this one, so it is replaced too.
        let adopted = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-adopted")
        let before = descriptor(adopted, filename: "IMG_2.HEIC", bytes: "theirs")
        checker.remoteItemsByNameHash["nh(IMG_2.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_2.HEIC)", contentHash: contentHash("theirs"), linkState: .active, linkID: "theirs")
        ]
        _ = try await pipeline.resolve(before)
        _ = try await pipeline.resolve(descriptor(adopted, filename: "IMG_2.JPG", bytes: "edited"))
        XCTAssertEqual(journal.entry(for: adopted).superseded, [PhotoUID(volumeID: "", nodeID: "theirs")])

        let foreign = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "shared")
        try await upload(descriptor(foreign, filename: "shared.HEIC", bytes: "before"), as: "foreign")
        var saved = try XCTUnwrap(store.record(for: foreign))
        saved.remoteVolumeID = "another"
        XCTAssertTrue(store.upsert(saved))
        _ = try await pipeline.resolve(descriptor(foreign, filename: "shared.JPG", bytes: "after"))
        XCTAssertTrue(journal.entry(for: foreign).isEmpty)
        XCTAssertNil(journal.entry(for: foreign).proven)

        // A trashed duplicate proves nothing that is still visible.
        let trashed = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-trashed")
        checker.remoteItemsByNameHash["nh(IMG_4.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_4.HEIC)", contentHash: contentHash("gone"), linkState: .trashed, linkID: "gone")
        ]
        _ = try await pipeline.resolve(descriptor(trashed, filename: "IMG_4.HEIC", bytes: "gone"))
        _ = try await pipeline.resolve(descriptor(trashed, filename: "IMG_4.JPG", bytes: "gone-edited"))
        XCTAssertTrue(journal.entry(for: trashed).isEmpty)

        // A file of a watched folder has no photo-library edit.
        let file = UploadSourceIdentity.file(URL(fileURLWithPath: "/folder/IMG_3.HEIC"))
        try await upload(descriptor(file, filename: "IMG_3.HEIC", bytes: "first"), as: "file-old")
        _ = try await pipeline.resolve(descriptor(file, filename: "IMG_3.HEIC", bytes: "second"))
        XCTAssertTrue(journal.entry(for: file).isEmpty)
    }

    func testTheJournalRetiresTrashedPhotosWithTheirRelatedPhotosAndSurvivesARelaunch() throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "a"), for: asset)
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "b"), for: asset)

        try journal.settle(["a"], related: ["a-video"], trashed: true, for: asset)
        try journal.settle(["b"], related: [], trashed: false, for: asset)

        let reopened = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(
            reopened.entry(for: asset), EditReplacementJournalEntry(superseded: [], retired: ["a", "a-video"]))
    }

    func testTheReplacementHistoryNamesProvenMainsNewestFirstAndSurvivesARelaunch() throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "z-old"), for: asset)
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "a-new"), for: asset)
        try journal.addProven("z-old", inherited: [], for: asset)
        try journal.addProven("a-new", inherited: ["ancestor"], for: asset)
        try journal.settle(["z-old", "a-new"], related: ["b-video"], trashed: true, for: asset)
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "edit"), for: asset)
        try journal.addProven("edit", inherited: [], for: asset)

        let reopened = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(reopened.entry(for: asset).retired, ["z-old", "a-new", "b-video"])
        XCTAssertEqual(
            reopened.entry(for: asset).replacementHistory(excluding: []),
            [["edit"], ["a-new"], ["ancestor"], ["z-old"]],
            "newest first, with what a remote photo replaced, and without related files")

        try reopened.settle(["edit"], related: [], trashed: false, for: asset)
        XCTAssertEqual(reopened.entry(for: asset).replacementHistory(excluding: []), [], "a kept link names nothing")
        XCTAssertFalse(reopened.entry(for: asset).proven?.contains("edit") == true)
    }

    func testAJournalFromAnEarlierBuildDecodesWithoutARetireIntent() throws {
        let encoded = Data(
            #"{"photoLibraryAsset|asset-1|primary":{"superseded":[],"retired":["old"],"uploadedEdit":true}}"#.utf8)
        try encoded.write(to: directory.appendingPathComponent(EditReplacementJournalFileStore.fileName))

        let reopened = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(reopened.entry(for: asset).retired, ["old"])
        XCTAssertNil(reopened.entry(for: asset).retireIntent)
        XCTAssertTrue(reopened.entry(for: asset).lastUploadWasEdit)
    }

    private var logURL: URL { directory.appendingPathComponent(EditReplacementJournalFileStore.logFileName) }

    func testAChangeAppendsOneLineInsteadOfWritingEveryEntry() throws {
        for index in 0..<200 {
            let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-\(index)")
            try journal.recordUpload(edited: true, for: source)
        }
        let before = try Data(contentsOf: logURL).count

        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: asset)

        let grown = try Data(contentsOf: logURL).count - before
        XCTAssertLessThan(grown, 300, "one change writes one line, not the 200 other entries")
        let reopened = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(reopened.entry(for: asset).superseded.map(\.nodeID), ["old"])
        XCTAssertTrue(
            reopened.entry(for: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-199"))
                .lastUploadWasEdit)
    }

    func testTheLogIsRewrittenWhenItHoldsManyMoreLinesThanEntries() throws {
        // Each compaction runs at once after its change here; the app runs it away from the caller.
        journal = try XCTUnwrap(
            EditReplacementJournalFileStore(accountDataDirectory: directory, scheduleCompaction: { $0() }))
        for round in 0..<1_500 {
            try journal.recordUpload(edited: round % 2 == 0, for: asset)
            try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old-\(round)"), for: asset)
            try journal.settle(["old-\(round)"], related: [], trashed: false, for: asset)
        }
        let lines = try String(decoding: Data(contentsOf: logURL), as: UTF8.self).split(separator: "\n")

        XCTAssertLessThanOrEqual(lines.count, 1_001, "the log stays bounded")
        let reopened = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(reopened.entry(for: asset), journal.entry(for: asset))
    }

    func testALineCutOffByAStopIsDroppedAndTheLogStaysUsable() throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "kept"), for: asset)
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"key":"photoLibraryAsset|asset-1|primary","ent"#.utf8))
        try handle.close()

        let reopened = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(reopened.entry(for: asset).superseded.map(\.nodeID), ["kept"])
        try reopened.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "next"), for: asset)
        let again = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(again.entry(for: asset).superseded.map(\.nodeID), ["kept", "next"])
    }

    func testAnEarlierBuildCannotReadTheJournalOnceTheLogHoldsIt() throws {
        let earlierURL = directory.appendingPathComponent(EditReplacementJournalFileStore.fileName)
        try Data(#"{"photoLibraryAsset|asset-1|primary":{"superseded":[],"retired":["old"]}}"#.utf8)
            .write(to: earlierURL)

        let migrated = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(migrated.entry(for: asset).retired, ["old"])
        let barrier = try Data(contentsOf: earlierURL)
        XCTAssertNil(
            try? JSONDecoder().decode([String: EditReplacementJournalEntry].self, from: barrier),
            "an earlier build finds no journal it can read, so it keeps earlier uploads")
        let reopened = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        XCTAssertEqual(reopened.entry(for: asset).retired, ["old"], "the log, not the barrier, holds the journal")
    }

    func testTheFirstLineOfANewJournalBlocksEarlierBuildsAsWell() throws {
        let earlierURL = directory.appendingPathComponent(EditReplacementJournalFileStore.fileName)
        XCTAssertFalse(FileManager.default.fileExists(atPath: earlierURL.path))

        try journal.recordUpload(edited: true, for: asset)

        XCTAssertEqual(try Data(contentsOf: earlierURL), EditReplacementJournalFileStore.earlierBuildBarrier)
    }

    // MARK: - Log bytes

    /// The line format of the log, as the journal writes it. A fixture copy of the private type, so the tests can
    /// pin the bytes of each line.
    private struct LogLine: Encodable {
        let key: String
        let entry: EditReplacementJournalEntry?
    }

    private func logKey(_ source: UploadSourceIdentity) -> String {
        "\(source.kind.rawValue)|\(source.identifier)|\(source.resource.rawValue)"
    }

    /// `line` holds exactly the bytes that `JSONEncoder` writes for `expected`: the same length and the same JSON
    /// content. Only the order of the keys can differ, as it does between two writes of one value.
    private func assertLine(
        _ line: Data, is expected: LogLine, file: StaticString = #filePath, line number: UInt = #line
    ) throws {
        let encoded = try JSONEncoder().encode(expected)
        XCTAssertEqual(line.count, encoded.count, "the line has the encoded length", file: file, line: number)
        XCTAssertEqual(
            canonicalJSON(String(decoding: line, as: UTF8.self)),
            canonicalJSON(String(decoding: encoded, as: UTF8.self)),
            "the line holds the encoded content", file: file, line: number)
    }

    func testEachChangeAppendsExactlyItsEncodedLineAfterTheEarlierBytes() throws {
        let other = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-2")
        let changes: [(UploadSourceIdentity, () throws -> Void)] = [
            (asset, { try self.journal.recordUpload(edited: true, for: self.asset) }),
            (other, { try self.journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: other) }),
            (asset, { try self.journal.startDeletionCheck(at: Date(timeIntervalSince1970: 7), for: self.asset) }),
            (other, { try self.journal.settle(["old"], related: ["old-pair"], trashed: true, for: other) }),
            (asset, { try self.journal.clearDeletionCheck(for: self.asset) }),
            (asset, { try self.journal.recordUpload(edited: false, for: self.asset) }),
        ]
        var earlier = Data()
        for (source, change) in changes {
            try change()
            let bytes = try Data(contentsOf: logURL)
            XCTAssertEqual(bytes.prefix(earlier.count), earlier, "a change keeps every earlier byte")
            let added = bytes.dropFirst(earlier.count)
            XCTAssertEqual(added.last, UInt8(ascii: "\n"), "the line ends with a newline")
            XCTAssertEqual(added.filter { $0 == UInt8(ascii: "\n") }.count, 1, "a change adds one line")
            let entry = journal.entry(for: source)
            try assertLine(Data(added.dropLast()), is: LogLine(key: logKey(source), entry: entry.isEmpty ? nil : entry))
            earlier = bytes
        }
        XCTAssertTrue(journal.entry(for: asset).isEmpty, "the last line of asset-1 holds no entry")
        XCTAssertEqual(
            try Data(contentsOf: directory.appendingPathComponent(EditReplacementJournalFileStore.fileName)),
            EditReplacementJournalFileStore.earlierBuildBarrier)
    }

    /// The bytes of a rewritten log: one line for each entry, sorted by key, each with its newline.
    private func assertRewrittenLog(
        _ entries: [UploadSourceIdentity: EditReplacementJournalEntry], file: StaticString = #filePath,
        line number: UInt = #line
    ) throws {
        let bytes = try Data(contentsOf: logURL)
        XCTAssertEqual(bytes.last, UInt8(ascii: "\n"), file: file, line: number)
        let lines = bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
        let expected = entries.map { LogLine(key: logKey($0.key), entry: $0.value) }.sorted { $0.key < $1.key }
        XCTAssertEqual(lines.count, expected.count, "one line for each entry", file: file, line: number)
        for (line, expectedLine) in zip(lines, expected) {
            try assertLine(Data(line), is: expectedLine, file: file, line: number)
        }
    }

    func testOpeningALogWithACutOffLineRewritesItAsOneSortedLinePerEntry() throws {
        let other = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-0")
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "a"), for: asset)
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "b"), for: other)
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "c"), for: asset)
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"key":"photo"#.utf8))
        try handle.close()

        let reopened = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))

        try assertRewrittenLog([asset: reopened.entry(for: asset), other: reopened.entry(for: other)])
    }

    /// The change whose line makes the log hold more than 1,000 lines, and more than twice its entries, rewrites the log
    /// as one sorted line per entry; the next change appends after that.
    func testTheChangeThatCrossesTheLineLimitRewritesTheLogAsOneSortedLinePerEntry() throws {
        // The compaction runs at once after the change here; the app runs it away from the caller.
        journal = try XCTUnwrap(
            EditReplacementJournalFileStore(accountDataDirectory: directory, scheduleCompaction: { $0() }))
        let other = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-0")
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "other"), for: other)
        for index in 0..<999 {
            try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "n\(index)"), for: asset)
        }
        XCTAssertEqual(try lineCount(), 1_000, "1,000 lines do not cross the limit")

        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "n999"), for: asset)
        try assertRewrittenLog([asset: journal.entry(for: asset), other: journal.entry(for: other)])

        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "later"), for: other)
        let lines = try Data(contentsOf: logURL).split(separator: UInt8(ascii: "\n"))
        XCTAssertEqual(lines.count, 3, "the next change is appended to the rewritten log")
        try assertLine(Data(lines[2]), is: LogLine(key: logKey(other), entry: journal.entry(for: other)))
    }

    private func lineCount() throws -> Int {
        try Data(contentsOf: logURL).split(separator: UInt8(ascii: "\n")).count
    }

    func testAnEarlierBuildFileBecomesOneSortedLinePerEntryBehindTheBarrier() throws {
        let earlierURL = directory.appendingPathComponent(EditReplacementJournalFileStore.fileName)
        try Data(
            (#"{"photoLibraryAsset|asset-9|primary":{"superseded":[],"retired":["x"]},"#
                + #""photoLibraryAsset|asset-1|primary":{"superseded":[],"retired":["old"]}}"#).utf8
        ).write(to: earlierURL)
        let later = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-9")

        let migrated = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))

        try assertRewrittenLog([asset: migrated.entry(for: asset), later: migrated.entry(for: later)])
        XCTAssertEqual(try Data(contentsOf: earlierURL), EditReplacementJournalFileStore.earlierBuildBarrier)
    }

    func testTheAppOpensOneJournalForEachDirectory() throws {
        let other = directory.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let first = try XCTUnwrap(EditReplacementJournalFileStore.shared(accountDataDirectory: other))
        let second = try XCTUnwrap(EditReplacementJournalFileStore.shared(accountDataDirectory: other))

        XCTAssertTrue(first === second, "two stores of one log would write over each other's lines")
        try first.recordUpload(edited: true, for: asset)
        XCTAssertTrue(second.entry(for: asset).lastUploadWasEdit)
    }

    func testADamagedLineInsideTheLogDisablesReplacement() throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "a"), for: asset)
        let valid = try Data(contentsOf: logURL)
        try (Data("not json\n".utf8) + valid).write(to: logURL)

        XCTAssertNil(EditReplacementJournalFileStore(accountDataDirectory: directory))
    }

    func testAnUnreadableJournalDisablesReplacementInsteadOfForgettingWaitingPhotos() throws {
        try Data("not json".utf8).write(to: directory.appendingPathComponent(EditReplacementJournalFileStore.fileName))

        XCTAssertNil(EditReplacementJournalFileStore(accountDataDirectory: directory))
    }

    func testRetiredLinksHaveNoLimitSoAnUndoAfterManyEditsStillUploads() throws {
        for edit in 0..<100 {
            try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "edit-\(edit)"), for: asset)
            try journal.settle(["edit-\(edit)"], related: ["edit-\(edit)-original"], trashed: true, for: asset)
        }

        XCTAssertEqual(journal.entry(for: asset).retired.count, 200)
        XCTAssertTrue(journal.entry(for: asset).retired.contains("edit-0-original"))
    }

    // MARK: - Dedupe rules

    func testASecondaryOfAReplacingEditIgnoresItsCopyUnderTheEarlierPhoto() async throws {
        let original = UploadSourceIdentity(
            kind: .photoLibraryAsset, identifier: "asset-1", resource: .photoKit(role: "originalPhoto", ordinal: 0))
        try await upload(descriptor(original, filename: "IMG_1.HEIC", bytes: "original"), as: "original-old")

        let strict = try await pipeline.resolve(
            descriptor(
                original, filename: "IMG_1.HEIC", bytes: "original", mainRemoteLinkID: "edited-new",
                requiresRelatedMatch: true))
        XCTAssertEqual(strict.decision, .upload, "the earlier copy moves to the trash with the earlier photo")
        await pipeline.uploadDidFail(descriptor(original, filename: "IMG_1.HEIC", bytes: "original"))

        checker.relatedLinkIDsByMainLinkID["edited-new"] = ["original-new"]
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)", contentHash: contentHash("original"), linkState: .active,
                linkID: "original-new")
        ]
        await pipeline.invalidateCachedRemoteState()
        let retried = try await pipeline.resolve(
            descriptor(
                original, filename: "IMG_1.HEIC", bytes: "original", mainRemoteLinkID: "edited-new",
                requiresRelatedMatch: true))
        XCTAssertEqual(
            retried.decision, .skip(.activeDuplicate, remoteLinkID: "original-new"),
            "a copy under the edited photo settles the secondary, so a retry uploads nothing twice")
    }

    func testUndoingAnEditUploadsTheOriginalAgainInsteadOfAdoptingAHiddenOrTrashedCopy() async throws {
        // State after one completed replacement: the original "old" is trashed (retired); the edited photo
        // "edited" is the current upload and carries the original as its hidden related photo "hidden".
        try await upload(descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated"), as: "edited")
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: asset)
        try journal.settle(["old"], related: [], trashed: true, for: asset)
        let hiddenSource = UploadSourceIdentity(
            kind: .photoLibraryAsset, identifier: "asset-1", resource: .photoKit(role: "originalPhoto", ordinal: 0))
        store.upsert(
            UploadIdentityRecord(
                source: hiddenSource, filename: "IMG_1.HEIC", correctedName: "IMG_1.HEIC", fileSize: 10,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                sha1Hex: UploadContentSHA1.hexString(digest: digest("original")), nameHash: "nh(IMG_1.HEIC)",
                contentHash: contentHash("original"), hashKeyEpoch: checker.epoch, remoteVolumeID: "vol",
                remoteLinkID: "hidden", outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue,
                updatedAt: Date()))
        checker.relatedLinkIDsByMainLinkID["edited"] = ["hidden"]
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)", contentHash: contentHash("original"), linkState: .trashed, linkID: "old"),
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)", contentHash: contentHash("original"), linkState: .active, linkID: "hidden"),
        ]

        let reverted = try await pipeline.resolve(descriptor(asset, filename: "IMG_1.HEIC", bytes: "original"))

        XCTAssertEqual(reverted.decision, .upload, "the original shows as a photo again")
        XCTAssertEqual(journal.entry(for: asset).superseded, [PhotoUID(volumeID: "vol", nodeID: "edited")])
    }

    func testAPhotoThePersonTrashedStaysTrashed() async throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: asset)
        try journal.settle(["old"], related: [], trashed: true, for: asset)
        checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.JPG)", contentHash: contentHash("rotated"), linkState: .trashed,
                linkID: "deleted-by-person")
        ]

        let result = try await pipeline.resolve(descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated"))

        XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "deleted-by-person"))
    }

    func testOmittedReplacementVisibilityNeverManufacturesAKnownDeletion() async throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: asset)
        try journal.settle(["old"], related: [], trashed: true, for: asset)
        let hash = contentHash("rotated")
        checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [
            .init(nameHash: "nh(IMG_1.JPG)", contentHash: hash, linkState: .active, linkID: "unknown")
        ]
        // Same content exists under another name; neither listing proves this link's trash state.
        checker.remoteItemsByContentHash[hash] = .init(
            nameHash: "nh(Another.JPG)", contentHash: hash, linkState: .active, linkID: "cross-name")
        checker.linkVisibilityByID["unknown"] = .some(nil)
        checker.linkVisibilityByID["cross-name"] = .some(nil)
        let d = descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated")
        // The unknown copy blocks the upload: the photo waits for it (#1678).
        await assertCheckFails(pipeline, d)
        XCTAssertNotEqual(store.record(for: asset)?.outcome, "duplicateTrashed")
        checker.remoteItemsByNameHash = [:]
        checker.remoteItemsByContentHash = [:]
        await pipeline.invalidateCachedRemoteState()
        let retried = try await pipeline.resolve(d)
        XCTAssertEqual(retried.decision, .awaitDeletionCheck, "absence cannot retain a fabricated deletion")
    }

    func testReplacementVisibilityWithoutExplicitStateCannotProveAnActiveCopy() async throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: asset)
        try journal.settle(["old"], related: [], trashed: true, for: asset)
        checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [
            .init(
                nameHash: "nh(IMG_1.JPG)", contentHash: contentHash("rotated"),
                linkState: .active, linkID: "unproven")
        ]
        checker.linkVisibilityByID["unproven"] = .init(
            isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false)
        await assertCheckFails(pipeline, descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated"))
        XCTAssertFalse(try XCTUnwrap(store.record(for: asset)).provesUpload)
    }

    func testReplacementVisibilityWithoutExplicitStateCannotMakeAMainLinkedCopyRelated() async throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: asset)
        try journal.settle(["old"], related: [], trashed: true, for: asset)
        checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [
            .init(
                nameHash: "nh(IMG_1.JPG)", contentHash: contentHash("rotated"),
                linkState: .active, linkID: "unproven")
        ]
        // The decoded metadata answer without State that still carries Photo role data with a main photo.
        checker.linkVisibilityByID["unproven"] = .init(
            isActive: true, mainPhotoLinkID: "some-main", hasExplicitPhotoState: false)
        let d = descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated")

        // A role without a state proves no related file, so the unknown copy is no deletion question: the photo
        // waits for it (#1678).
        await assertCheckFails(pipeline, d)

        // Consent for exactly this version must not upload past an unknown copy either.
        try journal.backUpAgain(
            revision: UploadBackupRevision(date: Date(timeIntervalSince1970: 1_700_000_000)), for: asset)
        let journalBefore = journal.entry(for: asset)
        await pipeline.invalidateCachedRemoteState()

        await assertCheckFails(pipeline, d)

        XCTAssertNotEqual(store.record(for: asset)?.outcome, "duplicateTrashed", "no deletion is claimed")
        XCTAssertFalse(store.record(for: asset)?.provesUpload ?? false)
        XCTAssertEqual(journal.entry(for: asset), journalBefore, "the journal settles and consumes nothing")
        let resolver = try XCTUnwrap(pipeline)
        let finished = expectation(description: "a second resolve obtains the released claims")
        let retry = Task { () -> (any Error)? in
            defer { finished.fulfill() }
            do {
                _ = try await resolver.resolve(d)
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [finished], timeout: 2)
        await resolver.uploadDidFail(d)  // Unblock a broken implementation after the assertion.
        let retryError = await retry.value
        guard case .internalFailure(.remoteCopyNotFinal)? = retryError as? UploadError else {
            return XCTFail("the second check waits as well, got \(String(describing: retryError))")
        }
    }

    func testReplacementVisibilityWithAnExplicitStateKeepsRelatedFilesAndLiveMainPhotos() async throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: asset)
        try journal.settle(["old"], related: [], trashed: true, for: asset)
        let d = descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated")
        checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [
            .init(
                nameHash: "nh(IMG_1.JPG)", contentHash: contentHash("rotated"),
                linkState: .active, linkID: "related")
        ]
        checker.linkVisibilityByID["related"] = .init(
            isActive: true, mainPhotoLinkID: "some-main", hasExplicitState: true)

        let related = try await pipeline.resolve(d)

        XCTAssertEqual(
            related.decision, .awaitDeletionCheck,
            "an active related file of another photo is no backup, so the deletion question stays")

        checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [
            .init(
                nameHash: "nh(IMG_1.JPG)", contentHash: contentHash("rotated"),
                linkState: .active, linkID: "live")
        ]
        checker.linkVisibilityByID["live"] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        await pipeline.invalidateCachedRemoteState()

        let live = try await pipeline.resolve(d)

        XCTAssertEqual(live.decision, .skip(.activeDuplicate, remoteLinkID: "live"))
        XCTAssertTrue(try XCTUnwrap(store.record(for: asset)).provesUpload)
    }

    func testInactiveVisibilityWithoutATrashStateDoesNotInventDeletion() async throws {
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "old"), for: asset)
        try journal.settle(["old"], related: [], trashed: true, for: asset)
        checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.JPG)", contentHash: contentHash("rotated"), linkState: .active,
                linkID: "trashed-since")
        ]
        // Inactive visibility alone distinguishes neither trash, draft nor permanent deletion.
        checker.linkVisibilityByID["trashed-since"] = RemoteLinkVisibility(isActive: false, mainPhotoLinkID: nil)

        // The unknown state blocks the upload without manufacturing a deletion: the photo waits (#1678).
        await assertCheckFails(pipeline, descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated"))
        XCTAssertNotEqual(store.record(for: asset)?.outcome, "duplicateTrashed")
    }

    // MARK: - A copy of the edit without a state (#1657)

    /// The answers of a state read: an active main photo, an unfinished upload, a trashed photo, a related file.
    private let liveMain = RemoteLinkVisibility(
        isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
    private let unfinishedUpload = RemoteLinkVisibility(
        isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true,
        isExplicitDraft: true)
    private let trashedMain = RemoteLinkVisibility(
        isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1_700_000_000,
        hasExplicitPhotoState: true)
    private let relatedFile = RemoteLinkVisibility(
        isActive: true, mainPhotoLinkID: "another-photo", hasExplicitState: true, hasExplicitPhotoState: true)

    /// The photo was backed up as "old", and the server shows "old" as an active main photo. The person edited the
    /// photo, so the edit replaces "old". The duplicate answer lists `rows` for the edit's name. The read of `copy`
    /// answers `state`; a nil `state` answers without the link.
    private func liveEdit(
        rows: [RemotePhotoDuplicate], copy: String = "other-device", state: RemoteLinkVisibility?,
        externalIdentifier: String? = nil
    ) async throws -> UploadResourceDescriptor {
        try await upload(descriptor(asset, filename: "IMG_1.HEIC", bytes: "original"), as: "old")
        checker.linkVisibilityByID["old"] = .some(liveMain)
        checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = rows
        checker.linkVisibilityByID[copy] = .some(state)
        return descriptor(asset, filename: "IMG_1.JPG", bytes: "rotated", externalIdentifier: externalIdentifier)
    }

    /// A row of the edit's name and bytes, by default without LinkState: another device's upload of the same edit.
    private func editRow(
        _ linkID: String? = "other-device", state: RemotePhotoDuplicate.LinkState? = nil
    ) -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: "nh(IMG_1.JPG)", contentHash: contentHash("rotated"), linkState: state, linkID: linkID)
    }

    /// Asserts that the check of `edit` waits for the copy and records neither a backup nor a deletion.
    private func assertTheEditWaits(
        _ edit: UploadResourceDescriptor, file: StaticString = #filePath, line: UInt = #line
    ) async {
        await assertCheckFails(pipeline, edit, file: file, line: line)
        XCTAssertNil(store.record(for: asset)?.outcome, "nothing is recorded", file: file, line: line)
        XCTAssertEqual(
            journal.entry(for: asset).superseded, [PhotoUID(volumeID: "vol", nodeID: "old")],
            "the photo that the edit replaces stays the only target", file: file, line: line)
    }

    func testAnEditWaitsForAnotherDevicesUnfinishedUploadOfTheSameEdit() async throws {
        let edit = try await liveEdit(rows: [editRow()], state: unfinishedUpload)

        await assertTheEditWaits(edit)
    }

    func testAnEditWaitsWhileTheReadOfTheCopyProvesNothing() async throws {
        let noState = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: false, hasExplicitPhotoState: false)
        let noRole = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: false)
        let edit = try await liveEdit(rows: [editRow()], state: nil)
        await assertTheEditWaits(edit)
        for state in [noState, noRole] {
            checker.linkVisibilityByID["other-device"] = .some(state)
            await pipeline.invalidateCachedRemoteState()

            await assertTheEditWaits(edit)
        }
    }

    func testAnEditSettlesOnAnotherDevicesFinishedCopyOfTheSameEdit() async throws {
        let edit = try await liveEdit(rows: [editRow()], state: liveMain)

        let result = try await pipeline.resolve(edit)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "other-device"))
        XCTAssertTrue(try XCTUnwrap(store.record(for: asset)).provesUpload)
        XCTAssertNil(result.lineage, "nothing uploads, so nothing is replaced")
    }

    /// The same check runs again while the copy is unfinished, then after the other device finished it. Every wait
    /// releases its claims, so a check of the same photo on the same pipeline runs at once.
    func testARepeatedCheckWaitsUntilTheOtherDeviceFinishesAndThenSettles() async throws {
        let edit = try await liveEdit(rows: [editRow()], state: unfinishedUpload)
        await assertTheEditWaits(edit)
        let resolver = try XCTUnwrap(pipeline)
        let again = expectation(description: "the repeated check does not wait for a claim")
        let repeated = Task { () -> (any Error)? in
            defer { again.fulfill() }
            do {
                _ = try await resolver.resolve(edit)
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [again], timeout: 2)
        await resolver.uploadDidFail(edit)  // Unblock a broken implementation after the assertion.
        let repeatedError = await repeated.value
        guard case .internalFailure(.remoteCopyNotFinal)? = repeatedError as? UploadError else {
            return XCTFail("the repeated check waits for the copy as well, got \(String(describing: repeatedError))")
        }

        checker.linkVisibilityByID["other-device"] = .some(liveMain)
        await pipeline.invalidateCachedRemoteState()
        let settled = try await pipeline.resolve(edit)

        XCTAssertEqual(settled.decision, .skip(.activeDuplicate, remoteLinkID: "other-device"))
    }

    /// A read that fails for another reason than the network proves nothing: the edit waits, nothing uploads (#1673).
    func testAFailedReadOfTheCopyKeepsTheEditWaiting() async throws {
        let edit = try await liveEdit(rows: [editRow()], state: liveMain)
        failReadsAfterTheFirst(with: UploadError.internalFailure(.linkVisibilityIncomplete))
        let failures = PhotoDiagnostics.shared.counter("upload.omittedStateReadFailed")

        await assertTheEditWaits(edit)

        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.omittedStateReadFailed"), failures + 1)
    }

    /// A network failure of that read ends the check with its own error, so the backup retries without an attempt.
    func testANetworkFailureOfTheReadOfTheCopyEndsTheCheck() async throws {
        let edit = try await liveEdit(rows: [editRow()], state: liveMain)
        failReadsAfterTheFirst(with: URLError(.notConnectedToInternet))

        do {
            let result = try await pipeline.resolve(edit)
            XCTFail("a network failure decides nothing, got \(result.decision)")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
        XCTAssertNil(store.record(for: asset)?.outcome)
    }

    func testACancelledReadOfTheCopyEndsTheCheckAndReleasesItsClaims() async throws {
        let edit = try await liveEdit(rows: [editRow()], state: liveMain)
        let resolver = try XCTUnwrap(pipeline)
        let checker = try XCTUnwrap(checker)
        let holder = CancellableTaskHolder()
        // The first read proves the replaced photo live; the second is the read of the copy.
        checker.onVisibilityLookup = { if checker.linkVisibilityCallCount == 1 { holder.cancel() } }
        let task = Task { try await resolver.resolve(edit) }
        holder.set(task)

        do {
            let result = try await task.value
            XCTFail("a cancelled check decides nothing, got \(result.decision)")
        } catch {
            XCTAssertTrue(UploadError.isCancellation(error), "got \(error)")
        }
        checker.onVisibilityLookup = nil
        XCTAssertNil(store.record(for: asset)?.outcome)

        let settled = expectation(description: "the next check does not wait for a claim of the cancelled one")
        let next = Task {
            let result = try await resolver.resolve(edit)
            settled.fulfill()
            return result
        }
        await fulfillment(of: [settled], timeout: 2)
        await resolver.uploadDidFail(edit)  // Unblock a broken implementation after the assertion.
        let result = try await next.value
        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "other-device"))
    }

    /// A row without a state, without a link (absent or empty) and without a client identity is an unlinked mark: a
    /// copy of these bytes that is gone. The photo is live, so the mark is an earlier version, as a copy in the trash
    /// is, and the edit uploads without a question (#1648; it waited before, #1673).
    func testAnUnlinkedMarkOfALiveEditIsAnEarlierVersion() async throws {
        let edit = try await liveEdit(rows: [editRow(nil)], state: nil)
        for link in ["", nil] as [String?] {
            checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [editRow(link)]
            await pipeline.invalidateCachedRemoteState()

            let result = try await pipeline.resolve(edit)
            if result.decision.uploadsBytes { await pipeline.uploadDidFail(edit) }

            XCTAssertEqual(result.decision, .upload, "\(String(describing: link))")
        }
    }

    /// The photo is live, so a copy in the trash is an earlier version that the backup replaced, not a deletion by
    /// the person; a related file of another photo is no backup. Both rules hold for a row without LinkState after
    /// its read, as for the same row with an explicit LinkState, and the edit uploads.
    func testATrashedCopyAndARelatedFileLetTheEditUploadWithOrWithoutALinkState() async throws {
        let edit = try await liveEdit(rows: [], state: nil)
        let cases: [(RemotePhotoDuplicate.LinkState, RemoteLinkVisibility)] = [
            (.trashed, trashedMain), (.active, relatedFile),
        ]
        for (explicit, state) in cases {
            for row in [editRow(), editRow(state: explicit)] {
                checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [row]
                checker.linkVisibilityByID["other-device"] = .some(state)
                await pipeline.invalidateCachedRemoteState()

                let result = try await pipeline.resolve(edit)
                await pipeline.uploadDidFail(edit)

                XCTAssertEqual(result.decision, .upload, "\(explicit) \(String(describing: row.linkState))")
            }
        }
    }

    /// An earlier upload of this photo that the edit replaces never settles the edit, whatever its state, with or
    /// without LinkState: the backup moves it to the trash itself.
    func testAnEarlierUploadThatTheEditReplacesNeverSettlesItWithOrWithoutALinkState() async throws {
        let edit = try await liveEdit(rows: [], copy: "earlier-upload", state: liveMain)
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "earlier-upload"), for: asset)
        for row in [editRow("earlier-upload"), editRow("earlier-upload", state: .active)] {
            checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [row]
            await pipeline.invalidateCachedRemoteState()

            let result = try await pipeline.resolve(edit)
            await pipeline.uploadDidFail(edit)

            XCTAssertEqual(result.decision, .upload, "\(String(describing: row.linkState))")
        }
    }

    /// A photo of another asset with the edit's name and bytes never settles the edit, with or without LinkState.
    func testAPhotoOfAnotherAssetNeverSettlesTheEditWithOrWithoutALinkState() async throws {
        let edit = try await liveEdit(rows: [], copy: "other-asset", state: liveMain, externalIdentifier: "cloud-1")
        checker.externalIdentifierByMainLinkID = ["old": "cloud-1", "other-asset": "cloud-2"]
        let lastUpload = try XCTUnwrap(store.record(for: asset))
        for row in [editRow("other-asset"), editRow("other-asset", state: .active)] {
            // Each check starts from the manifest row of "old". This device adopted the photo of another asset earlier;
            // its iCloud identifier names the other asset, so the check leaves it out of the targets.
            XCTAssertTrue(store.upsert(lastUpload))
            try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "other-asset"), for: asset)
            checker.remoteItemsByNameHash["nh(IMG_1.JPG)"] = [row]
            await pipeline.invalidateCachedRemoteState()

            let result = try await pipeline.resolve(edit)
            await pipeline.uploadDidFail(edit)

            XCTAssertEqual(result.decision, .upload, "\(String(describing: row.linkState))")
        }
    }

    /// The first state read of the check (the replaced photo) answers; every later read throws `error`.
    private func failReadsAfterTheFirst(with error: any Error) {
        let checker = checker!
        checker.onVisibilityLookup = {
            if checker.linkVisibilityCallCount >= 1 { checker.linkVisibilityError = error }
        }
    }

    // MARK: - Replacement

    func testTheReplacementCarriesFavoriteAndAlbumsOverBeforeItTrashesTheEarlierPhoto() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        let new = PhotoUID(volumeID: "vol", nodeID: "new")
        try supersedeOwnUpload(old)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, new]
        remote.favorites = [old]
        let albums = FakeAlbumCarryOver()
        albums.memberships[old] = [
            SeriesAlbumReference(volumeID: "vol", albumID: "own-album"),
            SeriesAlbumReference(volumeID: "shared-vol", albumID: "shared-album"),
        ]
        checker.relatedLinkIDsByMainLinkID["old"] = ["old-video"]
        checker.partlyTrashedCompounds["old"] = compound("old", related: ["old-video": "video"], deleted: ["gone"])
        checker.partlyTrashedCompounds["new"] = compound(
            "new", related: ["new-original": "old", "new-video": "video"], deleted: ["deleted"])
        for (id, photo) in checker.partlyTrashedCompounds {
            checker.linkVisibilityByID[id] = .init(
                isActive: true, mainPhotoLinkID: nil, hasExplicitState: true,
                relatedPhotoLinkIDs: photo.allRelatedLinkIDs)
        }
        let replacement = makeReplacement(remote, albums: albums)

        try await replacement.replaceSuperseded(
            of: asset, with: PhotoUID(volumeID: "", nodeID: "new"), edited: true, holdsOriginal: true,
            originalSHA1Hex: ["old"])

        XCTAssertEqual(store.ownershipReads.count, 2, "one scan per proof, including after carry-over")
        XCTAssertTrue(store.ownershipReads.allSatisfy { $0.isSuperset(of: ["old", "old-video", "new-video"]) })
        XCTAssertEqual(remote.favoriteCalls, [[new]])
        XCTAssertEqual(remote.favoriteReads, 2, "one read before carry-over and one after")
        XCTAssertEqual(albums.addCalls.map(\.albumID), ["own-album"], "a shared album is never a write target")
        XCTAssertEqual(albums.addCalls.first?.uids, [new])
        XCTAssertEqual(remote.trashCalls, [[old]])
        XCTAssertEqual(
            journal.entry(for: asset),
            EditReplacementJournalEntry(
                superseded: [], retired: ["old", "old-video"], uploadedEdit: true, proven: ["old"]))
    }

    func testTheReplacementReadsTheAlbumsOfTheEarlierPhotoFreshBeforeTheTrash() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        let new = PhotoUID(volumeID: "vol", nodeID: "new")
        try supersedeOwnUpload(old)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, new]
        // Another device added the earlier photo to a second album after this device cached its albums.
        let albums = CachedAlbumCarryOver(remote: remote)
        albums.cached[old] = [SeriesAlbumReference(volumeID: "vol", albumID: "album-1")]
        albums.current[old] = [
            SeriesAlbumReference(volumeID: "vol", albumID: "album-1"),
            SeriesAlbumReference(volumeID: "vol", albumID: "album-2"),
        ]
        let replacement = makeReplacement(remote, albums: albums)

        try await replacement.replaceSuperseded(
            of: asset, with: PhotoUID(volumeID: "", nodeID: "new"), edited: true, holdsOriginal: true,
            originalSHA1Hex: ["old"])

        XCTAssertEqual(albums.addCalls.map(\.albumID).sorted(), ["album-1", "album-2"])
        XCTAssertTrue(albums.addCalls.allSatisfy { $0.uids == [new] && $0.trashCallsBefore == 0 })
        XCTAssertEqual(remote.trashCalls, [[old]])
    }

    func testTheReplacementNeverTrashesThePhotoThatCarriesTheNewOne() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        try supersedeOwnUpload(old)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, PhotoUID(volumeID: "vol", nodeID: "new")]
        checker.relatedLinkIDsByMainLinkID["old"] = ["new"]
        let replacement = makeReplacement(remote)

        try await replacement.replaceSuperseded(
            of: asset, with: PhotoUID(volumeID: "vol", nodeID: "new"), edited: true, holdsOriginal: true,
            originalSHA1Hex: ["old"])

        XCTAssertTrue(remote.trashCalls.isEmpty, "the trash takes related photos along")
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])
    }

    private func makeReplacement(
        _ remote: FakeEditReplacementRemote, albums: any SeriesAlbumCarryOver = FakeAlbumCarryOver(),
        features: AppFeaturePolicy = .production
    ) -> EditedPhotoReplacement {
        checker.committedVisibility = { [unowned checker = checker!] id in
            let live = remote.active.contains { $0.nodeID == id }
            let main = checker.relatedLinkIDsByMainLinkID.first { $0.value.contains(id) }?.key
            return .init(isActive: live, mainPhotoLinkID: main, hasExplicitState: true, trashTime: live ? nil : 1)
        }
        return EditedPhotoReplacement(
            remote: remote, albums: albums, relations: checker, identities: store, journal: journal, features: features)
    }

    private var off: AppFeaturePolicy {
        AppFeaturePolicy(requirements: [:], switches: { AppFeatureSwitches(off: [.editReplacement]) })
    }

    func testASwitchedOffReplacementKeepsTheEarlierPhotoUntilTheSwitchReturns() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        let new = PhotoUID(volumeID: "vol", nodeID: "new")
        try supersedeOwnUpload(old)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, new]
        remote.favorites = [old]

        checker.linkVisibilityByID["old"] = .some(nil)
        checker.deletionMetadata = .init(states: [:], complete: false)
        let unknown = try await makeReplacement(remote, features: off).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true)
        XCTAssertEqual(unknown, .paused)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])
        XCTAssertTrue(journal.entry(for: asset).retired.isEmpty)
        checker.linkVisibilityByID = [:]
        let waiting = try await makeReplacement(remote, features: off).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(waiting, .paused)
        XCTAssertTrue(remote.trashCalls.isEmpty)
        XCTAssertTrue(remote.favoriteCalls.isEmpty)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])

        // Undo while the switch is still off. The original is the keeper again.
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        try supersedeOwnUpload(new)
        let undo = try await makeReplacement(remote, features: off).replaceSuperseded(
            of: asset, with: old, edited: false, holdsOriginal: true)
        XCTAssertEqual(undo, .paused)
        XCTAssertEqual(journal.entry(for: asset).superseded, [new])
        XCTAssertTrue(remote.trashCalls.isEmpty)

        let replaced = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: old, edited: false, holdsOriginal: true)
        XCTAssertEqual(replaced, .replaced(retiredAny: true))
        XCTAssertEqual(remote.trashCalls, [[new]])
        XCTAssertEqual(remote.active, [old])
    }

    func testAnEarlierPhotoThatAnotherLibraryAssetNeedsStays() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        try supersedeOwnUpload(old)
        // A duplicate in Photos proved its backup through the same photo.
        try await upload(
            descriptor(
                UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-duplicate"), filename: "IMG_9.HEIC",
                bytes: "shared"), as: "old")
        let remote = FakeEditReplacementRemote()
        remote.active = [old, PhotoUID(volumeID: "vol", nodeID: "new")]

        try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: PhotoUID(volumeID: "vol", nodeID: "new"), edited: true, holdsOriginal: true,
            originalSHA1Hex: ["old"])

        XCTAssertTrue(remote.trashCalls.isEmpty)
        XCTAssertTrue(journal.entry(for: asset).superseded.isEmpty)
    }

    func testAnEarlierPhotoStaysWhenTheNewCompoundDoesNotHoldTheOriginal() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        try supersedeOwnUpload(old)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, PhotoUID(volumeID: "vol", nodeID: "new")]

        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: PhotoUID(volumeID: "vol", nodeID: "new"), edited: true, holdsOriginal: false)

        XCTAssertEqual(outcome, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the earlier photo may be the only copy of the original")
        XCTAssertEqual(
            journal.entry(for: asset).superseded, [old], "an upload that holds the original replaces it later")

        remote.active.remove(old)
        let afterDeletion = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: false)
        XCTAssertEqual(afterDeletion, .waiting)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])
        XCTAssertNil(journal.entry(for: asset).gone)
    }

    func testOnlyAnUneditedPrimaryOrAnOriginalSecondaryHoldsTheOriginal() {
        XCTAssertTrue(
            EditedPhotoReplacement.holdsOriginal(
                editRevision: .revision(UploadBackupRevision(rawValue: 1)), secondaries: []))
        XCTAssertTrue(
            EditedPhotoReplacement.holdsOriginal(
                editRevision: .unavailable, secondaries: [.photoKit(role: "originalPhoto", ordinal: 0)]))
        XCTAssertTrue(
            EditedPhotoReplacement.holdsOriginal(
                editRevision: .unavailable, secondaries: [.photoKit(role: "originalVideo", ordinal: 0)]))
        XCTAssertFalse(
            EditedPhotoReplacement.holdsOriginal(
                editRevision: .unavailable,
                secondaries: [.livePairedVideo, .photoKit(role: "adjustmentData", ordinal: 0)]))
    }

    /// A manifest row of `asset` that names `linkID`, as the backup writes it after an upload.
    private func row(_ resource: UploadSourceIdentity.Resource, at linkID: String) -> UploadSourceIdentity {
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: asset.identifier, resource: resource)
        store.upsert(
            UploadIdentityRecord(
                source: source, filename: linkID, correctedName: linkID, fileSize: 1, modificationDate: .distantPast,
                sha1Hex: linkID, nameHash: "nh(\(linkID))", contentHash: "ch(\(linkID))", hashKeyEpoch: "epoch",
                remoteVolumeID: "vol", remoteLinkID: linkID,
                outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue, updatedAt: .distantPast))
        return source
    }

    /// The journal entry that an edit writes for an earlier upload of this photo: a target that proves itself.
    private func supersedeOwnUpload(_ uid: PhotoUID) throws {
        try journal.addSuperseded(uid, for: asset)
        try journal.addProven(uid.nodeID, inherited: [], for: asset)
        checker.compoundsByMainLinkID[uid.nodeID] = compound(uid.nodeID, related: [:])
        checker.compoundsByMainLinkID["new"] = compound("new", related: ["new-original": "old"])
    }

    private func supersede(_ nodeID: String, related: Set<String> = []) -> (PhotoUID, FakeEditReplacementRemote) {
        let old = PhotoUID(volumeID: "vol", nodeID: nodeID)
        try? supersedeOwnUpload(old)
        checker.relatedLinkIDsByMainLinkID[nodeID] = related
        var earlier = Dictionary(uniqueKeysWithValues: related.map { ($0, $0) })
        if journal.entry(for: asset).lastUploadWasEdit { earlier["old-original"] = "new" }
        checker.compoundsByMainLinkID[nodeID] = compound(nodeID, related: earlier)
        if related.contains("old-adjustments") {
            checker.compoundsByMainLinkID["new"] = compound(
                "new", related: ["new-original": "old", "new-adjustments": "old-adjustments"])
        }
        let remote = FakeEditReplacementRemote()
        // The photo that replaces the earlier one is in the library, like the upload that just finished.
        remote.active = [old, new]
        return (old, remote)
    }

    private let new = PhotoUID(volumeID: "vol", nodeID: "new")

    private func compound(_ main: String, related: [String: String], deleted: Set<String> = []) -> UploadRemoteCompound
    {
        func file(_ linkID: String, _ content: String) -> UploadRemoteCompound.File {
            .init(linkID: linkID, contentHash: "ch(\(content))", nameHash: "nh(\(linkID))", mimeType: "image/jpeg")
        }
        return UploadRemoteCompound(
            main: file(main, main), related: related.sorted { $0.key < $1.key }.map { file($0.key, $0.value) },
            tags: [], externalIdentifier: nil, captureDate: nil, modificationDate: nil,
            allRelatedLinkIDs: deleted.union(related.keys))
    }

    /// The server lists the same video under the earlier photo and the new one.
    private func haveTheVideoUnderBoth(_ main: String) {
        checker.compoundsByMainLinkID[main] = compound(main, related: [main + "-video": "video"])
        checker.compoundsByMainLinkID["new"] = compound(
            "new", related: ["new-original": main, "new-video": "video"])
    }

    func testAnUnprovenEarlierPhotoStaysWhenOneOfItsFilesHasNoTwinUnderTheNewPhoto() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        try journal.addSuperseded(old, for: asset)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, new]
        checker.compoundsByMainLinkID["old"] = compound(
            "old", related: ["old-video": "video", "old-adjustments": "older-adjustments"])
        checker.compoundsByMainLinkID["new"] = compound(
            "new", related: ["new-original": "old", "new-video": "video"])

        // Another device removed the new photo before the end.
        remote.active = [old]
        let removed = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(removed, .replacementGone)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])

        remote.active = [old, new]
        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(outcome, .kept)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the trash would take the only copy of the adjustments along")
        XCTAssertTrue(journal.entry(for: asset).superseded.isEmpty)

        // The adjustments are in the trash. A restore must not put them under a trashed photo.
        try journal.addSuperseded(old, for: asset)
        checker.compoundsByMainLinkID["old"] = nil
        checker.partlyTrashedCompounds["old"] = compound("old", related: ["old-video": "video"])
        let partlyTrashed = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(partlyTrashed, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty)
        XCTAssertTrue(checker.relatedLookups.isEmpty, "the compound names the related files")

        // With a twin of each file the trash loses nothing, so the photo leaves.
        try journal.addSuperseded(old, for: asset)
        checker.compoundsByMainLinkID["old"] = compound("old", related: ["old-video": "video"])
        let replaced = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(replaced, .replaced(retiredAny: true))
        XCTAssertEqual(remote.trashCalls, [[old]])
        XCTAssertEqual(Set(journal.entry(for: asset).retired), ["old", "old-video"])
    }

    func testAnUnprovenEarlierEditWithoutRelatedFilesStaysWhenNoFileHoldsItsBytes() async throws {
        // An earlier edit without related files, adopted again after a reinstall: only its main file holds the render.
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        try journal.addSuperseded(old, for: asset)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, new]
        checker.compoundsByMainLinkID["old"] = compound("old", related: [:])
        checker.compoundsByMainLinkID["new"] = compound("new", related: ["new-original": "original"])

        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["original"])

        XCTAssertEqual(outcome, .kept)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the trash would take the only copy of the earlier edit along")
    }

    func testCancellationInEveryOptionalReplacementReadPreservesTheJournal() async throws {
        for route in ["remote-target", "replacement", "unproven"] {
            for failure in [
                URLError(.cancelled) as any Error, UploadError.cancelled,
                UploadError.transport(code: -999, message: "cancelled"),
            ] {
                let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: UUID().uuidString)
                let old = PhotoUID(volumeID: "vol", nodeID: "old")
                let remote = FakeEditReplacementRemote()
                remote.active = [old, new]
                let relations = FakeChecker()
                relations.linkActivityProvider = { _ in true }
                if route == "unproven" {
                    try journal.addSuperseded(old, for: source)
                } else {
                    try journal.addRemoteSuperseded(old, for: source)
                }
                let earlier = compound("old", related: [:])
                relations.compoundsByMainLinkID["old"] = .init(
                    main: earlier.main, related: earlier.related, tags: [], externalIdentifier: "cloud",
                    captureDate: Date(timeIntervalSince1970: 1), modificationDate: Date(timeIntervalSince1970: 1))
                relations.externalMainLinks["cloud"] = (links: ["old"], complete: true)
                relations.replacedLinks["old"] = (links: [], complete: true)
                relations.replacingLinks["old"] = (links: [], complete: true)
                relations.compoundErrorsByMainLinkID[route == "replacement" ? "new" : "old"] = [failure]
                let executor = EditedPhotoReplacement(
                    remote: remote, albums: FakeAlbumCarryOver(),
                    relations: relations, identities: store, journal: journal)
                let before = journal.entry(for: source)
                do {
                    _ = try await executor.replaceSuperseded(
                        of: source, with: new, edited: true, holdsOriginal: true,
                        externalIdentifier: "cloud", localEditTime: Date(timeIntervalSince1970: 2),
                        localCreationDate: Date(timeIntervalSince1970: 1), externalIdentifierIsUnique: true)
                    XCTFail("\(route) must propagate cancellation")
                } catch { XCTAssertTrue(UploadError.isCancellation(error)) }
                XCTAssertEqual(journal.entry(for: source), before)
                XCTAssertTrue(remote.trashCalls.isEmpty)
            }
        }
    }

    func testAFailedCompoundReadOfAnUnprovenPhotoRetriesTheReplacementLater() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        try journal.addSuperseded(old, for: asset)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, new]
        checker.compoundsByMainLinkID["old"] = compound("old", related: ["old-video": "video"])
        checker.compoundsByMainLinkID["new"] = compound(
            "new", related: ["new-original": "old", "new-video": "video"])
        checker.compoundErrorsByMainLinkID["old"] = [
            UploadError.transport(code: NSURLErrorTimedOut, message: "offline"),
            UploadError.retryableBackend(code: 503, message: "unavailable"),
        ]

        for _ in 0..<2 {
            do {
                try await makeReplacement(remote).replaceSuperseded(
                    of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
                XCTFail("a transient failure retries the replacement")
            } catch {}
            XCTAssertEqual(journal.entry(for: asset).superseded, [old], "the earlier photo still waits")
            XCTAssertTrue(remote.trashCalls.isEmpty)
        }

        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(outcome, .replaced(retiredAny: true))
        XCTAssertEqual(remote.trashCalls, [[old]])
    }

    func testAnIncompleteOrFinalCompoundAnswerKeepsAnUnprovenPhoto() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        let remote = FakeEditReplacementRemote()
        remote.active = [old, new]
        checker.compoundsByMainLinkID["new"] = compound(
            "new", related: ["new-original": "old", "new-video": "video"])

        // The server state is incomplete: no compound.
        try journal.addSuperseded(old, for: asset)
        let incomplete = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(incomplete, .waiting)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])

        // A failure that a retry cannot fix.
        try journal.addSuperseded(old, for: asset)
        checker.compoundErrorsByMainLinkID["old"] = [UploadError.backend("The name cannot be decrypted")]
        let final = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(final, .waiting)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])
        XCTAssertTrue(remote.trashCalls.isEmpty)
    }

    func testOtherBytesOfAPhotoThatWasNeverEditedReplaceNothing() async throws {
        let (_, remote) = supersede("old")

        try await makeReplacement(remote).replaceSuperseded(of: asset, with: new, edited: false, holdsOriginal: true)

        XCTAssertTrue(remote.trashCalls.isEmpty, "only an edit or its undo replaces the earlier photo")
        XCTAssertTrue(journal.entry(for: asset).isEmpty)
    }

    func testUndoingAnEditThatTheBackupUploadedReplacesTheEdit() async throws {
        try await makeReplacement(FakeEditReplacementRemote()).replaceSuperseded(
            of: asset, with: PhotoUID(volumeID: "vol", nodeID: "edit"), edited: true, holdsOriginal: true,
            originalSHA1Hex: ["old"])
        XCTAssertTrue(journal.entry(for: asset).lastUploadWasEdit)
        let (old, remote) = supersede("edit")

        try await makeReplacement(remote).replaceSuperseded(of: asset, with: new, edited: false, holdsOriginal: true)

        XCTAssertEqual(remote.trashCalls, [[old]])
        XCTAssertFalse(journal.entry(for: asset).lastUploadWasEdit)
    }

    func testAPhotoThatAnEarlierBuildReplacedCountsAsEdited() async throws {
        // Journals of earlier builds have no edit flag, only the retired photos.
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "original"), for: asset)
        try journal.settle(["original"], related: [], trashed: true, for: asset)
        let (old, remote) = supersede("edit")

        try await makeReplacement(remote).replaceSuperseded(of: asset, with: new, edited: false, holdsOriginal: true)

        XCTAssertEqual(remote.trashCalls, [[old]])
    }

    func testAnEarlierPhotoStaysWhileTheLivePhotoVideoLivesOnlyUnderIt() async throws {
        let video = row(.livePairedVideo, at: "old-video")
        let (old, remote) = supersede("old", related: ["old-video"])

        let waiting = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(waiting, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the edit did not upload the video of the Live Photo again")
        XCTAssertEqual(
            journal.entry(for: asset).superseded, [old], "the earlier photo waits instead of staying for good")

        // The next edit uploads the video again under the new photo.
        _ = row(.livePairedVideo, at: "new-video")
        haveTheVideoUnderBoth("old")
        try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(remote.trashCalls, [[old]])
        XCTAssertEqual(store.record(for: video)?.remoteLinkID, "new-video")
    }

    func testATrashedPairedVideoTwinCannotProveTheOriginalWasCarriedOver() async throws {
        _ = row(.livePairedVideo, at: "old-video")
        let twin = row(.photoKit(role: "pairedVideo", ordinal: 0), at: "trash-video")
        var trashed = try XCTUnwrap(store.record(for: twin))
        trashed.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
        XCTAssertTrue(store.upsert(trashed))
        let (old, remote) = supersede("old", related: ["old-video"])
        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(outcome, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])
    }

    func testAStillPhotoReplacesItsLivePhotoOnceThePairedVideoIsUploadedAsAPlainFile() async throws {
        // The Live Photo backup recorded the video as a Live Photo video. With the Live effect off, the new photo
        // carries the same video again as a plain related file.
        let liveVideo = row(.livePairedVideo, at: "old-video")
        let plainVideo = row(.photoKit(role: "pairedVideo", ordinal: 0), at: "new-video")
        let (old, remote) = supersede("old", related: ["old-video"])
        haveTheVideoUnderBoth("old")
        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(outcome, .replaced(retiredAny: true))
        XCTAssertEqual(remote.trashCalls, [[old]])
        XCTAssertNotEqual(store.record(for: liveVideo)?.remoteLinkID, "old-video", "the trashed video proves no backup")
        XCTAssertEqual(store.record(for: plainVideo)?.remoteLinkID, "new-video")
    }

    func testALivePhotoReplacesItsStillOnceThePairedVideoIsUploadedAsALivePhotoVideo() async throws {
        _ = row(.photoKit(role: "pairedVideo", ordinal: 0), at: "old-video")
        _ = row(.livePairedVideo, at: "new-video")
        // Turning the Live effect on again undoes the edit that turned it off.
        try journal.recordUpload(edited: true, for: asset)
        let (old, remote) = supersede("old", related: ["old-video"])
        checker.compoundsByMainLinkID["new"] = compound("new", related: ["new-video": "old-video"])
        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: false, holdsOriginal: true)

        XCTAssertEqual(outcome, .replaced(retiredAny: true))
        XCTAssertEqual(remote.trashCalls, [[old]])
    }

    func testAPairedVideoWhoseBothIdentitiesNameTheEarlierPhotoKeepsItWaiting() async throws {
        _ = row(.livePairedVideo, at: "old-video")
        _ = row(.photoKit(role: "pairedVideo", ordinal: 0), at: "old-video")
        let (old, remote) = supersede("old", related: ["old-video"])

        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(outcome, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the video lives only under the earlier photo")
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])
    }

    func testAWaitingUndoStillReplacesTheEditOnItsNextAttempt() async throws {
        _ = row(.livePairedVideo, at: "old-video")
        try journal.recordUpload(edited: true, for: asset)
        let (old, remote) = supersede("old", related: ["old-video"])

        let first = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: false, holdsOriginal: true)
        let second = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: false, holdsOriginal: true)

        XCTAssertEqual(first, .waiting)
        XCTAssertEqual(second, .waiting, "the retry still knows that the waiting upload undoes an edit")
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])
        XCTAssertTrue(remote.trashCalls.isEmpty)
    }

    func testEarlierPhotosDoNotWaitForAPhotoThatThePersonTrashed() async throws {
        _ = row(.livePairedVideo, at: "old-video")
        let (old, remote) = supersede("old", related: ["old-video"])
        remote.active = [old]

        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(outcome, .replacementGone)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the earlier photo stays")

        // The edit still has not returned on the next attempt.
        XCTAssertTrue(store.forgetRemoteLinks(["old-video"], of: asset))
        let before = journal.entry(for: asset)
        let late = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(late, .replacementGone)
        XCTAssertTrue(remote.trashCalls.isEmpty)
        XCTAssertEqual(journal.entry(for: asset), before, "no trash was prepared")
    }

    func testAReplacementDropsOnlyTargetsProvenToBelongToAnotherVolume() async throws {
        let (old, remote) = supersede("old")
        let foreign = PhotoUID(volumeID: "other", nodeID: "stale")
        try supersedeOwnUpload(foreign)
        remote.active.insert(foreign)
        let before = journal.entry(for: asset)
        for (volume, primary) in [("", PhotoUID(volumeID: "", nodeID: "new")), ("vol", foreign)] {
            remote.volumeID = volume
            do {
                try await makeReplacement(remote).replaceSuperseded(
                    of: asset, with: primary, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
                XCTFail("the replacement must belong to the known library")
            } catch SeriesDissolutionError.notOwnLibrary {}
            XCTAssertEqual(journal.entry(for: asset), before)
            XCTAssertTrue(remote.trashCalls.isEmpty)
        }

        try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(remote.trashCalls, [[old]])
        let settled = journal.entry(for: asset)
        XCTAssertTrue(settled.allSuperseded.isEmpty)
        XCTAssertFalse(settled.namedLinkIDs.contains(foreign.nodeID))
    }

    func testAReplacementThatAnotherDeviceRemovesNeverCountsAsBackedUp() async throws {
        let (old, remote) = supersede("old")
        remote.active = [old]

        let before = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(before, .replacementGone)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the earlier photo is the only copy")

        remote.active = [old, new]
        for state in [
            RemoteLinkVisibility(isActive: true, mainPhotoLinkID: "other", hasExplicitState: true),
            .init(isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, isExplicitDraft: true),
            .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: false),
        ] {
            checker.linkVisibilityByID["new"] = state
            let pending = try await makeReplacement(remote).replaceSuperseded(
                of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
            XCTAssertEqual(pending, .waiting)
            XCTAssertTrue(remote.trashCalls.isEmpty)
            XCTAssertEqual(journal.entry(for: asset).superseded, [old])
        }
        checker.linkVisibilityByID["new"] = .some(nil)
        checker.deletionMetadata = .init(states: ["new": 1], complete: true)
        let omitted = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(omitted, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty)
        checker.linkVisibilityByID = [:]
        remote.removedDuringTrash = [new]
        for _ in 0..<2 {
            let after = try await makeReplacement(remote).replaceSuperseded(
                of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
            XCTAssertEqual(after, .replacementGone, "no copy is left in the library")
        }
        XCTAssertEqual(journal.entry(for: asset).superseded, [old], "a retry knows the replaced photo")
    }

    func testAnAlbumThatAnotherDeviceAddsDuringTheCarryOverReachesTheReplacement() async throws {
        let (old, remote) = supersede("old")
        let albums = FakeAlbumCarryOver()
        albums.memberships[old] = [SeriesAlbumReference(volumeID: "vol", albumID: "album-1")]
        albums.addedDuringWrite[old] = [SeriesAlbumReference(volumeID: "vol", albumID: "album-2")]

        let replacement = makeReplacement(remote, albums: albums)
        let pending = try await replacement.replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(pending, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])

        try await replacement.replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(Set(albums.memberships[new, default: []].map(\.albumID)), ["album-1", "album-2"])
        XCTAssertEqual(remote.trashCalls, [[old]])
    }

    func testCarryOverExpiresTheProofOfTheFilesAndFavorite() async throws {
        for change in ["attachment", "original", "favorite", "role", "drift"] {
            let (old, remote) = supersede("old")
            let albums = FakeAlbumCarryOver()
            albums.memberships[old] = [.init(volumeID: "vol", albumID: "own")]
            albums.duringWrite = { [self] in
                switch change {
                case "attachment": checker.compoundsByMainLinkID["old"] = compound("old", related: ["late": "only"])
                case "original": checker.compoundsByMainLinkID["new"] = compound("new", related: [:])
                case "favorite": remote.favorites.insert(old)
                case "drift":
                    checker.linkVisibilityByID["old"] = .init(
                        isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, relatedPhotoLinkIDs: ["late"])
                default:
                    checker.linkVisibilityByID["new"] = .init(
                        isActive: true, mainPhotoLinkID: "other", hasExplicitState: true)
                }
            }
            let result = try await makeReplacement(remote, albums: albums).replaceSuperseded(
                of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
            XCTAssertEqual(result, change == "attachment" ? .kept : .waiting)
            XCTAssertTrue(remote.trashCalls.isEmpty)
            XCTAssertNil(journal.entry(for: asset).retireIntent)
        }
    }

    private func editedCompound(_ main: String, original: String) -> UploadRemoteCompound {
        func file(_ linkID: String, _ content: String, _ name: String) -> UploadRemoteCompound.File {
            .init(linkID: linkID, contentHash: "ch(\(content))", nameHash: name, mimeType: "text/xml")
        }
        return .init(
            main: file(main, main, main),
            related: [
                file("\(main)-file", main + "-data", "adjustments"), file("\(main)-original", original, "photo"),
            ],
            tags: [], externalIdentifier: nil, captureDate: nil, modificationDate: nil)
    }

    func testAFileThatAnotherDeviceAddedToAnOwnUploadNeverLeavesWithoutATwin() async throws {
        _ = row(.photoKit(role: "adjustmentData", ordinal: 0), at: "new-file")
        let (old, remote) = supersede("old", related: ["old-file", "old-original"])
        checker.compoundsByMainLinkID = [:]
        func replace(original: String = "old") async throws -> EditedPhotoReplacement.Outcome {
            try await makeReplacement(remote).replaceSuperseded(
                of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: [original])
        }
        let unreadable = try await replace()
        XCTAssertEqual(unreadable, .waiting)
        XCTAssertEqual(journal.entry(for: asset).superseded, [old])

        // An original main and an unrelated compound both lack proof of an earlier edit.
        for original in ["old", "unrelated"] {
            try supersedeOwnUpload(old)
            checker.compoundsByMainLinkID = [
                "old": editedCompound("old", original: original), "new": editedCompound("new", original: original),
            ]
            let unique = try await replace(original: original == "old" ? "old" : "missing")
            XCTAssertEqual(unique, original == "old" ? .kept : .waiting)
        }
        XCTAssertTrue(remote.trashCalls.isEmpty)
    }

    func testAFileOfAnotherNameOrTypeDoesNotCountAsTheNewEditFile() async throws {
        _ = row(.photoKit(role: "adjustmentData", ordinal: 0), at: "new-file")
        let (old, remote) = supersede("old", related: ["old-file", "old-original"])
        func file(
            _ linkID: String, _ content: String, _ name: String, type: String = "text/xml"
        ) -> UploadRemoteCompound.File {
            .init(linkID: linkID, contentHash: "ch(\(content))", nameHash: name, mimeType: type)
        }
        for other in [
            file("old-file", "old-data", "other-edit"),
            file("old-file", "old-data", "adjustments", type: "image/jpeg"),
        ] {
            try supersedeOwnUpload(old)
            checker.compoundsByMainLinkID = [
                "old": .init(
                    main: file("old", "old", "old"), related: [other, file("old-original", "photo", "photo")],
                    tags: [], externalIdentifier: nil, captureDate: nil, modificationDate: nil),
                "new": editedCompound("new", original: "photo"),
            ]
            let outcome = try await makeReplacement(remote).replaceSuperseded(
                of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["photo"])
            XCTAssertEqual(outcome, .kept, "the new edit has no file of the earlier name and type")
            XCTAssertTrue(remote.trashCalls.isEmpty)
        }
    }

    func testAnEarlierEditStaysWhenTheNewCompoundLacksTheOriginal() async throws {
        _ = row(.photoKit(role: "adjustmentData", ordinal: 0), at: "new-file")
        _ = row(.photoKit(role: "other", ordinal: 0), at: "old-original")
        let (old, remote) = supersede("old", related: ["old-file", "old-original"])
        try supersedeOwnUpload(old)
        checker.compoundsByMainLinkID = [
            "old": editedCompound("old", original: "photo"),
            "new": .init(
                main: .init(linkID: "new", contentHash: "ch(new)", nameHash: "new", mimeType: "text/xml"),
                related: [
                    .init(
                        linkID: "new-file", contentHash: "ch(new-data)", nameHash: "adjustments",
                        mimeType: "text/xml")
                ],
                tags: [], externalIdentifier: nil, captureDate: nil, modificationDate: nil),
        ]
        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["photo"])
        XCTAssertEqual(outcome, .waiting)
        checker.compoundsByMainLinkID = [
            "old": compound("old", related: ["movie": "same"]),
            "new": compound("new", related: ["copy": "same"]),
        ]
        let twinOnly = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(twinOnly, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty)
    }

    func testTwoEditFilesOfTheSameNameKeepTheEarlierPhoto() async throws {
        _ = row(.photoKit(role: "adjustmentData", ordinal: 0), at: "new-file")
        _ = row(.photoKit(role: "adjustmentData", ordinal: 1), at: "new-file2")
        let (old, remote) = supersede("old", related: ["old-file", "old-original"])
        try supersedeOwnUpload(old)
        func file(_ linkID: String, _ content: String, _ name: String) -> UploadRemoteCompound.File {
            .init(linkID: linkID, contentHash: "ch(\(content))", nameHash: name, mimeType: "text/xml")
        }
        checker.compoundsByMainLinkID = [
            "old": editedCompound("old", original: "photo"),
            "new": .init(
                main: file("new", "new", "new"),
                related: [
                    file("new-file", "new-data", "adjustments"), file("new-file2", "new-data2", "adjustments"),
                    file("new-original", "photo", "photo"),
                ],
                tags: [], externalIdentifier: nil, captureDate: nil, modificationDate: nil),
        ]
        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["photo"])
        XCTAssertEqual(outcome, .kept, "two edit files of the same name do not prove which one replaced it")
        XCTAssertTrue(remote.trashCalls.isEmpty)
    }

    func testAFileNamedByAnotherAssetDoesNotCountAsTheNewEditFile() async throws {
        let other = UploadSourceIdentity(
            kind: .photoLibraryAsset, identifier: "other-asset",
            resource: .photoKit(role: "adjustmentData", ordinal: 0))
        store.upsert(
            UploadIdentityRecord(
                source: other, filename: "new-file", correctedName: "new-file", fileSize: 1,
                modificationDate: .distantPast, sha1Hex: "new-file", nameHash: "nh(new-file)",
                contentHash: "ch(new-file)", hashKeyEpoch: "epoch", remoteVolumeID: "vol", remoteLinkID: "new-file",
                outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue, updatedAt: .distantPast))
        let (old, remote) = supersede("old", related: ["old-file", "old-original"])
        try supersedeOwnUpload(old)
        checker.compoundsByMainLinkID = [
            "old": editedCompound("old", original: "photo"),
            "new": editedCompound("new", original: "photo"),
        ]
        let outcome = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["photo"])
        XCTAssertEqual(outcome, .kept, "another asset's file does not prove this photo's earlier edit file")
        XCTAssertTrue(remote.trashCalls.isEmpty)
    }

    func testASecondEditReplacesAnEditThatPredatesTheJournal() async throws {
        _ = row(.photoKit(role: "other", ordinal: 0), at: "new-file")
        let (old, remote) = supersede("old", related: ["old-file", "old-original"])
        XCTAssertNil(journal.entry(for: asset).uploadedEdit)
        checker.compoundsByMainLinkID = [
            "old": editedCompound("old", original: "photo"),
            "new": editedCompound("new", original: "photo"),
        ]
        let edited = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["photo"])
        XCTAssertEqual(edited, .replaced(retiredAny: true))
        XCTAssertEqual(remote.trashCalls, [[old]])
    }

    func testTheOriginalOfAnEditStaysUntilAnUneditedPrimaryCarriesIt() async throws {
        _ = row(.photoKit(role: "originalPhoto", ordinal: 0), at: "old-original")
        try journal.recordUpload(edited: true, for: asset)
        let (old, remote) = supersede("old", related: ["old-original"])

        let waiting = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(waiting, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the new edit did not upload the original again")

        // The undo uploads the original itself as the new photo.
        try await makeReplacement(remote).replaceSuperseded(of: asset, with: new, edited: false, holdsOriginal: true)
        XCTAssertEqual(remote.trashCalls, [[old]])
    }

    func testRowsThatNameATrashedPhotoNoLongerProveABackup() async throws {
        let adjustments = row(.photoKit(role: "adjustmentData", ordinal: 0), at: "old-adjustments")
        let (old, remote) = supersede("old", related: ["old-adjustments"])

        try await makeReplacement(remote).replaceSuperseded(of: asset, with: new, edited: false, holdsOriginal: true)
        XCTAssertTrue(remote.trashCalls.isEmpty)
        XCTAssertEqual(store.record(for: adjustments)?.remoteLinkID, "old-adjustments")

        try journal.recordUpload(edited: true, for: asset)
        try supersedeOwnUpload(old)
        checker.compoundsByMainLinkID["old"] = compound(
            "old", related: ["old-original": "new", "old-adjustments": "old-adjustments"])
        try await makeReplacement(remote).replaceSuperseded(of: asset, with: new, edited: false, holdsOriginal: true)

        XCTAssertEqual(remote.trashCalls, [[old]])
        let forgotten = try XCTUnwrap(store.record(for: adjustments))
        XCTAssertNil(forgotten.remoteLinkID, "a trashed photo must not count as the backup of equal bytes")
        XCTAssertNil(forgotten.outcome)
        XCTAssertNil(store.trustedRecord(contentHash: "ch(old-adjustments)", hashKeyEpoch: "epoch"))
    }

    func testARestoredPhotoThatAnotherSourceAdoptedKeepsItsRow() async throws {
        // An earlier edit trashed "restored"; the person restored it, and a duplicate in Photos proved its backup.
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "restored"), for: asset)
        try journal.settle(["restored"], related: [], trashed: true, for: asset)
        try await upload(
            descriptor(
                UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-duplicate"), filename: "IMG_9.HEIC",
                bytes: "restored"), as: "restored")
        let (old, remote) = supersede("old")

        try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(remote.trashCalls, [[old]])
        XCTAssertEqual(
            store.sources(withRemoteLinkID: "restored")?.map(\.identifier), ["asset-duplicate"],
            "only the rows of the edited photo forget its trashed photos")
    }

    func testARetryAfterAFailedManifestWriteStillForgetsTheTrashedPhotos() async throws {
        let adjustments = row(.photoKit(role: "adjustmentData", ordinal: 0), at: "old-adjustments")
        let (old, remote) = supersede("old", related: ["old-adjustments"])
        store.rejectNextForget()

        do {
            try await makeReplacement(remote).replaceSuperseded(
                of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
            XCTFail("the manifest write fails")
        } catch UploadError.internalFailure(let failure) {
            XCTAssertEqual(failure, .identityManifestNotUpdated)
            XCTAssertEqual(failure.message, "Upload identity manifest could not be updated")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(remote.trashCalls, [[old]])

        XCTAssertTrue(journal.entry(for: asset).retired.isEmpty)
        XCTAssertEqual(journal.entry(for: asset).retireIntent, ["old": ["old-adjustments"]])
        checker.relatedLinkIDsByMainLinkID["old"] = []
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        let changed = try await makeReplacement(remote, features: off).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(changed, .replaced(retiredAny: true), "the cached rows still show the trashed photo")
        XCTAssertEqual(journal.entry(for: asset).retired, ["old", "old-adjustments"])
        XCTAssertNil(journal.entry(for: asset).retireIntent)
        XCTAssertEqual(remote.trashCalls, [[old]], "the trash runs once")
        XCTAssertNil(store.record(for: adjustments)?.remoteLinkID)
        XCTAssertTrue(journal.entry(for: asset).superseded.isEmpty)
    }

    func testARetryAfterPartialTrashRetiresOnlyTheConfirmedMainAndItsRecordedRelatedFiles() async throws {
        let first = PhotoUID(volumeID: "vol", nodeID: "first")
        let second = PhotoUID(volumeID: "vol", nodeID: "second")
        try supersedeOwnUpload(first)
        try supersedeOwnUpload(second)
        try journal.prepareToRetire(
            ["first": ["first-adjustments"], "second": ["second-video"]], for: asset)
        let adjustments = row(.photoKit(role: "adjustmentData", ordinal: 0), at: "first-adjustments")
        _ = row(.livePairedVideo, at: "second-video")
        checker.relatedLinkIDsByMainLinkID["second"] = ["second-video"]
        haveTheVideoUnderBoth("second")
        let remote = FakeEditReplacementRemote()
        remote.active = [second, new]
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))

        let paused = try await makeReplacement(remote, features: off).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: false)
        XCTAssertEqual(paused, .paused)
        XCTAssertEqual(journal.entry(for: asset).retired, ["first", "first-adjustments"])
        XCTAssertEqual(journal.entry(for: asset).superseded, [second])
        XCTAssertNil(store.record(for: adjustments)?.remoteLinkID)

        let waiting = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertEqual(waiting, .waiting)
        XCTAssertTrue(remote.trashCalls.isEmpty, "the remaining main protects the video")
        XCTAssertEqual(journal.entry(for: asset).retired, ["first", "first-adjustments"])
        XCTAssertEqual(journal.entry(for: asset).superseded, [second])
        XCTAssertNil(journal.entry(for: asset).retireIntent)
        XCTAssertNil(store.record(for: adjustments)?.remoteLinkID)

        _ = row(.livePairedVideo, at: "new-video")
        haveTheVideoUnderBoth("second")
        let replaced = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["second"])
        XCTAssertEqual(replaced, .replaced(retiredAny: true))
        XCTAssertEqual(remote.trashCalls, [[second]])
        XCTAssertEqual(
            Set(journal.entry(for: asset).retired), ["first", "first-adjustments", "second", "second-video"])
    }

    func testOnlyPhotoLibraryPhotosRecordTheirEdits() async throws {
        let file = UploadSourceIdentity.file(URL(fileURLWithPath: "/folder/IMG_3.HEIC"))

        try await makeReplacement(FakeEditReplacementRemote()).replaceSuperseded(
            of: file, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])

        XCTAssertTrue(journal.entry(for: file).isEmpty)
    }

    func testRelatedPhotosAreJournaledBeforeTheTrashSoACrashCannotLoseThem() async throws {
        let old = PhotoUID(volumeID: "vol", nodeID: "old")
        try supersedeOwnUpload(old)
        let remote = FakeEditReplacementRemote()
        remote.active = [old, PhotoUID(volumeID: "vol", nodeID: "new")]
        remote.trashFailures = 1
        checker.relatedLinkIDsByMainLinkID["old"] = ["old-video"]
        haveTheVideoUnderBoth("old")

        do {
            try await makeReplacement(remote).replaceSuperseded(
                of: asset, with: PhotoUID(volumeID: "vol", nodeID: "new"), edited: true, holdsOriginal: true,
                originalSHA1Hex: ["old"])
            XCTFail("the trash write fails")
        } catch {}

        XCTAssertTrue(journal.entry(for: asset).retired.isEmpty, "the failed trash leaves related files active")
        XCTAssertEqual(journal.entry(for: asset).retireIntent, ["old": ["old-video"]])
        XCTAssertEqual(journal.entry(for: asset).superseded, [old], "the earlier photo still waits for its trash")

        // On retry, the earlier main is still active and protects this source's original video.
        _ = row(.livePairedVideo, at: "old-video")
        let waiting = try await makeReplacement(remote).replaceSuperseded(
            of: asset, with: new, edited: true, holdsOriginal: true, originalSHA1Hex: ["old"])
        XCTAssertEqual(waiting, .waiting)
        XCTAssertNil(journal.entry(for: asset).retireIntent, "an active target loses the earlier trash intent")
        XCTAssertTrue(journal.entry(for: asset).retired.isEmpty)
        XCTAssertTrue(remote.trashCalls.isEmpty)
    }
}
