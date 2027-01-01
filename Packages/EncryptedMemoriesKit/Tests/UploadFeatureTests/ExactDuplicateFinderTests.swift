import Foundation
import PhotosCore
import UploadTestSupport
import XCTest
import os

@testable import UploadCore

final class ExactDuplicateFinderTests: XCTestCase {
    private var directory: URL!
    private var servers = ScenarioServers()
    private var copyRemotes: [(remote: CopyingDuplicateRemote, downloads: Int, uploads: Int)] = []
    private var unavailableProbes: [ObjectIdentifier: UnavailableCopyProbe] = [:]
    private var unavailableBudgets: [ObjectIdentifier: UnavailableCopyProbe.Counts] = [:]
    private var server: EditScenarioServer! {
        didSet {
            if let server { servers.append(server) }
        }
    }

    private struct ScenarioServers {
        private var servers: [EditScenarioServer] = []

        mutating func append(_ server: EditScenarioServer) { servers.append(server) }

        var relatedFileTransferCallCount: Int {
            servers.reduce(0) { $0 + $1.relatedFileTransferCallCount }
        }
    }
    private var store: UploadIdentityManifestStore!
    private var journal: EditReplacementJournalFileStore!
    private let epoch = "scenario-epoch"

    override func setUpWithError() throws {
        servers = ScenarioServers()
        copyRemotes = []
        unavailableProbes = [:]
        unavailableBudgets = [:]
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-duplicate-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try XCTUnwrap(
            UploadIdentityManifestStore(
                url: directory.appendingPathComponent(UploadIdentityManifestStore.databaseFileName)))
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        server = EditScenarioServer()
    }

    override func tearDownWithError() throws {
        if let server {
            let budget = unavailableBudgets[ObjectIdentifier(server)] ?? .init()
            XCTAssertEqual(
                server.relatedFileTransferCallCount, budget.downloads + budget.uploads,
                "Existing merge paths keep a zero budget unless the test explicitly expects a failed copy")
            XCTAssertEqual(
                servers.relatedFileTransferCallCount,
                unavailableBudgets.values.reduce(0) { $0 + $1.downloads + $1.uploads },
                "Every replaced server retains its independently declared transfer budget")
            for (id, probe) in unavailableProbes {
                XCTAssertEqual(
                    probe.counts, unavailableBudgets[id] ?? .init(), "Exact download/upload budget per server")
            }
        }
        for budget in copyRemotes {
            XCTAssertEqual(budget.remote.downloads.count, budget.downloads, "Exact download budget for this server")
            XCTAssertEqual(budget.remote.requests.count, budget.uploads, "Exact upload budget for this server")
        }
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private var finder: ExactDuplicateFinder { finder() }

    /// A new store of the journal file for each finder, as after a new launch.
    private var mergeJournal: ExactDuplicateMergeJournalFileStore {
        ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
    }

    private func finder(
        resolver: (any UploadIdentityResolving)? = nil, identities: (any UploadIdentityStore)? = nil,
        albums: (any SeriesAlbumCarryOver)? = nil, remote: (any ExactDuplicateRemote)? = nil,
        checker: (any UploadDuplicateChecking)? = nil, mergeJournal: (any ExactDuplicateMergeJournaling)? = nil
    ) -> ExactDuplicateFinder {
        let id = ObjectIdentifier(server!)
        let probe = unavailableProbes[id] ?? UnavailableCopyProbe(base: server)
        unavailableProbes[id] = probe
        var result = ExactDuplicateFinder(
            checker: checker ?? server,
            resolver: resolver ?? UploadDedupePipeline(store: store, checker: server, replacementJournal: journal),
            index: store, identities: identities ?? store, journal: journal,
            mergeJournal: mergeJournal ?? self.mergeJournal,
            remote: remote ?? probe, albums: albums ?? server)
        result.copyNetwork = { LibraryNetworkState() }
        result.relatedFileStagingParent = directory
        return result
    }

    private func digest(_ seed: String) -> Data {
        var digest = Data(repeating: 0, count: 20)
        for (index, byte) in seed.utf8.enumerated() { digest[index % 20] ^= byte }
        return digest
    }

    private func hash(_ seed: String) -> String { EditScenarioServer.contentHash(digest(seed)) }

    private func date(_ offset: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + offset) }

    /// Indexes every link that the server knows, trashed links too, as an index before its next refresh holds them.
    private func indexServer(extra: [UploadRemoteContentIndexRecord] = []) {
        let records = server.links.map {
            UploadRemoteContentIndexRecord(contentHash: $0.contentHash, hashKeyEpoch: epoch, remoteLinkID: $0.linkID)
        }
        XCTAssertTrue(
            store.seedRemoteContentIndex(
                records + extra, unresolvedIssues: [], hashKeyEpoch: epoch,
                checkpoint: .init(eventID: "event-1", refreshedAt: Date())))
    }

    private func onlyGroup() async throws -> ExactDuplicateGroup {
        let groups = try await finder.duplicateGroups().groups
        XCTAssertEqual(groups.count, 1)
        return try XCTUnwrap(groups.first)
    }

    /// A manifest row of a local source that counts `link` as its backup.
    @discardableResult
    private func row(
        _ identifier: String, names link: String, contentHash: String, epoch rowEpoch: String? = nil,
        fileSize: Int64 = 10, in manifest: UploadIdentityManifestStore? = nil
    ) -> UploadSourceIdentity {
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: identifier)
        XCTAssertTrue(
            (manifest ?? store).upsert(
                UploadIdentityRecord(
                    source: source, filename: "\(identifier).JPG", correctedName: "\(identifier).JPG",
                    fileSize: fileSize,
                    modificationDate: date(0), sha1Hex: "sha1", nameHash: "nh", contentHash: contentHash,
                    hashKeyEpoch: rowEpoch ?? epoch, remoteVolumeID: "vol", remoteLinkID: link,
                    outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue, updatedAt: date(0))))
        return source
    }

    private func requestsFor(_ pairs: [(ExactDuplicateGroup, PhotoUID)]) -> [ExactDuplicateMergeRequest] {
        pairs.map { ExactDuplicateMergeRequest(group: $0.0, kept: $0.1) }
    }

    /// The request that the screen sends without a choice of the person: it keeps the copy that `ranking` marks.
    private func marked(
        _ group: ExactDuplicateGroup, by ranking: ExactDuplicateFinder? = nil
    ) async throws -> [ExactDuplicateMergeRequest] {
        let ranked = await (ranking ?? finder).rankedMembers(of: [group])
        return preselected(group, try XCTUnwrap(ranked[group.id]?.first))
    }

    private var violations: [String] { server.steps.flatMap(\.violations) }

    private func count(_ action: String) -> Int { server.steps.filter { $0.action == action }.count }

    func testCopyTransportUsesRealStagingAndTheSharedServer() async throws {
        let kept = server.seedLink(digest: digest("main"))
        let source = server.seedLink(digest: digest("main"))
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 1, 1))
        let bytes = Data("original bytes".utf8)
        let related = try remote.seed(bytes, under: source, in: directory)
        let file = directory.appendingPathComponent("control.partial")
        let metadata = try await remote.downloadRelatedFile(related, to: file, allowsExpensiveNetwork: false)
        let staged = try ExactDuplicateStagedFile.read(at: file)
        var request = PhotoUploadRequest(
            queueItemID: UUID(), cancellationToken: UUID(), fileURL: file,
            name: metadata.filename, mediaType: metadata.mediaType, fileSize: staged.fileSize,
            captureTime: metadata.captureTime, modificationDate: metadata.modificationDate,
            tags: [], additionalMetadata: metadata.additionalMetadata, expectedSHA1: staged.sha1, mainPhotoUID: kept)
        request.allowsExpensiveNetwork = false

        let uploaded = try await remote.uploadRelatedFile(request)

        let read = try await server.compound(ofMainLink: kept.nodeID)
        let compound = try XCTUnwrap(read)
        XCTAssertEqual(compound.related.map(\.linkID), [uploaded.nodeID])
        XCTAssertEqual(compound.related.map(\.contentHash), [EditScenarioServer.contentHash(staged.sha1)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(state(of: related), .active)
        XCTAssertEqual(server.uploadRequestCount, 1)
        XCTAssertEqual(violations, [])
    }

    func testMergeCopiesDifferentRelatedFilesUnderTheFinalKeptPhoto() async throws {
        let kept = server.seedLink(digest: digest("main"))
        let source = server.seedLink(digest: digest("main"))
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 1, 1))
        let keptRelated = try remote.seed(Data("kept original".utf8), under: kept, in: directory)
        let sourceRelated = try remote.seed(Data("source original".utf8), under: source, in: directory)
        let details: Set = [StoredDetail(section: "Camera", field: "Test", value: Data("[1]".utf8))]
        // A copied file has no source asset, so it leaves this section behind.
        server.setStoredDetails(
            details.union([StoredDetail(section: "iOS.photos", field: "ICloudID", value: Data(#"["id"]"#.utf8))]),
            of: sourceRelated)
        let server = try XCTUnwrap(server)
        remote.afterUpload = { server.setStoredDetails(details, of: $0) }
        let sourceHash = try XCTUnwrap(server.links.first { $0.linkID == sourceRelated.nodeID }?.contentHash)
        let sourceRow = row("copied-original", names: sourceRelated.nodeID, contentHash: sourceHash)
        indexServer()
        let group = try await onlyGroup()
        let journal = mergeJournal
        remote.beforeTrash = {
            XCTAssertEqual(journal.pendingMerges()?.flatMap(\.members).map(\.link), [source.nodeID])
        }

        var copyingFinder = finder(remote: remote)
        copyingFinder.copyNetwork = { LibraryNetworkState() }
        let outcome = try await copyingFinder.merge(group, keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [source], keptDuplicates: [:]))
        let read = try await server.compound(ofMainLink: kept.nodeID)
        let fresh = try XCTUnwrap(read)
        XCTAssertEqual(fresh.related.count, 2)
        XCTAssertTrue(fresh.related.contains { $0.linkID == keptRelated.nodeID })
        let copied = try XCTUnwrap(fresh.related.first { $0.contentHash == sourceHash })
        XCTAssertNotEqual(copied.linkID, sourceRelated.nodeID)
        XCTAssertEqual(store.record(for: sourceRow)?.remoteLinkID, copied.linkID)
        XCTAssertEqual(state(of: kept), .active)
        XCTAssertEqual(state(of: source), .trashed)
        let request = try XCTUnwrap(remote.requests.first)
        XCTAssertEqual(request.mainPhotoUID, kept)
        XCTAssertEqual(request.name, CopyingDuplicateRemote.metadata.filename)
        XCTAssertEqual(request.expectedSHA1, try remote.digest(of: Data("source original".utf8), in: directory))
        XCTAssertEqual(request.fileSize, Int64(Data("source original".utf8).count))
        XCTAssertFalse(request.overrideExistingDraft)
        XCTAssertEqual(request.additionalMetadata, CopyingDuplicateRemote.metadata.additionalMetadata)
        XCTAssertEqual(request.captureTime, CopyingDuplicateRemote.metadata.captureTime)
        XCTAssertEqual(request.modificationDate, CopyingDuplicateRemote.metadata.modificationDate)
        XCTAssertEqual(request.tags, [])
        XCTAssertTrue(remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(violations, [])
    }

    private func copyingFinder(
        _ remote: CopyingDuplicateRemote, stagingParent: URL? = nil,
        network: @escaping @Sendable () -> LibraryNetworkState = { LibraryNetworkState() }
    ) -> ExactDuplicateFinder {
        var result = finder(remote: remote)
        result.copyNetwork = network
        if let stagingParent { result.relatedFileStagingParent = stagingParent }
        return result
    }

    @MainActor
    func testMergeAllShowsEachCopiedFileAndEachFinishedGroup() async throws {
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 2, 2))
        for name in ["group1", "group2"] {
            // Each copy has a file that the other lacks, so the kept photo gets one file.
            for index in 0..<2 {
                let copy = server.seedLink(digest: digest(name))
                _ = try remote.seed(Data("\(name) \(index)".utf8), under: copy, in: directory)
            }
        }
        indexServer()
        let model = ExactDuplicatesModel(finder: copyingFinder(remote))
        let lines = ShownLines()
        let note: @Sendable () async -> Void = { await MainActor.run { lines.append(model.mergeAllLine) } }
        remote.afterDownload = { _ in
            let report = RelatedFileTransferProgress.report
            await MainActor.run {
                // A late report of the first file moves no later group.
                lines.firstReport?(8, 8)
                lines.firstReport = lines.firstReport ?? report
            }
            await note()
        }
        remote.beforeTrash = note
        await model.load(checkAllGroups: true)

        await model.mergeAll()

        // The transfer of one file is half of a group: its download, its upload, and then the checks and the trash.
        XCTAssertEqual(lines.values.compactMap(\.fraction), [0.125, 0.25, 0.625, 0.75])
        // The line names the running group, and while a file is copied its size: the download is one half of it.
        let bytes = { (count: Int64) in ExactDuplicatesModel.byteText(count) }
        let size = " · " + L10n.string("duplicates.merge_progress_size \(bytes(4)) \(bytes(8))")
        let details = [(1, size), (1, ""), (2, size), (2, "")].map { group, size in
            L10n.string("duplicates.merge_progress_group \(group.formatted()) \(2.formatted())") + size
        }
        XCTAssertEqual(lines.values.map(\.detail), details)
        XCTAssertEqual(violations, [])
    }

    private func copyingScenario(
        downloads: Int = 1, uploads: Int = 1,
        transfer: ExactDuplicateRelatedFileTransfer? = nil
    ) throws -> (kept: PhotoUID, source: PhotoUID, related: PhotoUID, remote: CopyingDuplicateRemote) {
        let kept = server.seedLink(digest: digest("main"))
        let source = server.seedLink(digest: digest("main"))
        // The keeper carries a stored field that the source lacks, so its original must be copied over.
        server.setStoredDetails([.init(section: "Camera", field: "Make", value: Data("[1]".utf8))], of: kept)
        let remote = CopyingDuplicateRemote(base: server, transfer: transfer)
        copyRemotes.append((remote, downloads, uploads))
        let related = try remote.seed(Data("source original".utf8), under: source, in: directory)
        indexServer()
        return (kept, source, related, remote)
    }

    func testACopyThatNeededItsRelatedFileCopiedStillGivesItsCategoryTagsToTheKeptPhoto() async throws {
        let setup = try copyingScenario()
        server.setTags([PhotoTag.livePhotos.rawValue], of: setup.source)

        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [setup.source], keptDuplicates: [:]))
        XCTAssertEqual(server.links.first { $0.linkID == setup.kept.nodeID }?.tags, [PhotoTag.livePhotos.rawValue])
    }

    func testSharedAlbumAddedDuringRelatedUploadKeepsTheSource() async throws {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        setup.remote.afterUpload = { _ in base.fileIntoSharedAlbum(setup.source) }

        _ = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertTrue(setup.remote.trashes.isEmpty)
    }

    func testOrdinarySourceFiledIntoSharedAlbumWhileAnotherSourceUploadsStaysActive() async throws {
        let setup = try copyingScenario()
        let ordinary = server.seedLink(digest: digest("main"))
        let owner = row("ordinary", names: ordinary.nodeID, contentHash: hash("main"))
        let base = try XCTUnwrap(server)
        indexServer()
        setup.remote.afterUpload = { _ in base.fileIntoSharedAlbum(ordinary) }

        _ = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(state(of: ordinary), .active)
        XCTAssertEqual(store.record(for: owner)?.remoteLinkID, ordinary.nodeID)
        XCTAssertFalse(setup.remote.trashes.flatMap { $0 }.contains(ordinary))
    }

    func testFinalProofKeepsOrdinarySourcesWithNewTagsStoredFieldsOrFiles() async throws {
        let kept = server.seedLink(digest: digest("main"))
        let tagged = server.seedLink(digest: digest("main"))
        let rotated = server.seedLink(digest: digest("main"))
        let attached = server.seedLink(digest: digest("main"))
        let plain = server.seedLink(digest: digest("main"))
        let copies = [tagged, rotated, attached]
        let owners = copies.map { row($0.nodeID, names: $0.nodeID, contentHash: hash("main")) }
        let base = try XCTUnwrap(server)
        let bytes = digest("new attachment")
        let checker = CopyBoundaryChecker(
            base: base,
            beforeSuccessors: {
                base.setTags([9999], of: tagged)
                base.setStoredDetails(
                    [.init(section: "Camera", field: "Orientation", value: Data("[3]".utf8))], of: rotated)
                _ = base.seedLink(digest: bytes, main: attached)
            })
        server.share(kept)
        indexServer()

        let outcome = try await finder(checker: checker).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(
            outcome,
            .merged(
                kept: kept, trashed: [],
                keptDuplicates: [
                    plain: .unreadable, tagged: .unreadable, rotated: .unreadable, attached: .unreadable,
                ]))
        for (copy, owner) in zip(copies, owners) {
            XCTAssertEqual(state(of: copy), .active)
            XCTAssertEqual(store.record(for: owner)?.remoteLinkID, copy.nodeID)
        }
        XCTAssertEqual(violations, [])
    }

    func testCategoryAddedDuringRelatedUploadIsStillPresentAfterMerge() async throws {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        let tag = PhotoTag.portraits.rawValue
        setup.remote.afterUpload = { _ in base.setTags([tag], of: setup.source) }

        _ = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        let keeperHasTag = server.links.first { $0.linkID == setup.kept.nodeID }?.tags.contains(tag) == true
        XCTAssertTrue(state(of: setup.source) == .active || keeperHasTag)
    }

    func testSharedAlbumAddedDuringTagCarryOverKeepsTheSourceAndItsManifestRow() async throws {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        let tag = PhotoTag.portraits.rawValue
        server.setTags([tag], of: setup.source)
        let sourcePhoto = setup.source
        setup.remote.afterAddingTags = { base.fileIntoSharedAlbum(sourcePhoto) }
        let source = row("source", names: setup.source.nodeID, contentHash: hash("main"))

        _ = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, setup.source.nodeID)
        XCTAssertTrue(setup.remote.trashes.isEmpty)
    }

    func testACategoryMissingFromTheKeeperAfterCarryOverKeepsTheSource() async throws {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        server.setTags([PhotoTag.portraits.rawValue], of: setup.source)
        let kept = setup.kept
        setup.remote.afterAddingTags = { base.setTags([], of: kept) }

        _ = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertTrue(setup.remote.trashes.isEmpty)
    }

    func testARelatedTwinReplacedDuringCarryOverKeepsTheOriginalBinding() async throws {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        let temporaryDirectory = try XCTUnwrap(directory)
        let original = try XCTUnwrap(base.links.first { $0.linkID == setup.related.nodeID })
        let identity = row("related", names: original.linkID, contentHash: original.contentHash)
        server.setTags([PhotoTag.portraits.rawValue], of: setup.source)
        let kept = setup.kept
        setup.remote.afterAddingTags = { [weak remote = setup.remote] in
            let twin = try XCTUnwrap(base.links.first { $0.mainLinkID == kept.nodeID })
            base.personTrash(PhotoUID(volumeID: kept.volumeID, nodeID: twin.linkID))
            base.personEmptyTrash()
            _ = try XCTUnwrap(remote).seed(Data("source original".utf8), under: kept, in: temporaryDirectory)
        }

        _ = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(store.record(for: identity)?.remoteLinkID, original.linkID)
        XCTAssertTrue(setup.remote.trashes.isEmpty)
    }

    func testRestartAfterRelatedUploadReusesTheTwinBeforeTrash() async throws {
        let setup = try copyingScenario()
        setup.remote.afterUpload = { _ in throw ExactDuplicateRelatedFileTransferError.copyFailed(.transfer) }
        let group = try await onlyGroup()

        let interrupted = try await copyingFinder(setup.remote).merge(group, keeping: setup.kept)
        XCTAssertEqual(interrupted, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(server.uploadRequestCount, 1)
        setup.remote.afterUpload = nil
        let resumed = try await copyingFinder(setup.remote).merge(group, keeping: setup.kept)

        XCTAssertEqual(resumed, .merged(kept: setup.kept, trashed: [setup.source], keptDuplicates: [:]))
        XCTAssertEqual(server.uploadRequestCount, 1, "the next finder must use the already committed twin")
        XCTAssertEqual(setup.remote.downloads.count, 1)
        XCTAssertEqual(violations, [])
    }

    func testATwinAddedByAnotherDeviceSkipsThePendingUpload() async throws {
        let setup = try copyingScenario(uploads: 0)
        let remote = setup.remote
        let kept = setup.kept
        let directory = try XCTUnwrap(directory)
        remote.afterDownload = { _ in _ = try remote.seed(Data("source original".utf8), under: kept, in: directory) }

        let outcome = try await copyingFinder(remote).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [setup.source], keptDuplicates: [:]))
        XCTAssertEqual(server.uploadRequestCount, 0)
        XCTAssertTrue(remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(violations, [])
    }

    func testRepeatedSourceHashesRequireDistinctRelatedTwins() async throws {
        for existing in 0...2 {
            server = EditScenarioServer()
            let setup = try copyingScenario(downloads: 2 - existing, uploads: 2 - existing)
            let bytes = Data("source original".utf8)
            let second = try setup.remote.seed(bytes, under: setup.source, in: directory)
            for _ in 0..<existing { _ = try setup.remote.seed(bytes, under: setup.kept, in: directory) }
            let contentHash = EditScenarioServer.contentHash(try setup.remote.digest(of: bytes, in: directory))
            let firstRow = row("first", names: setup.related.nodeID, contentHash: contentHash)
            let secondRow = row("second", names: second.nodeID, contentHash: contentHash)
            indexServer()

            let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

            XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [setup.source], keptDuplicates: [:]))
            let read = try await server.compound(ofMainLink: setup.kept.nodeID)
            let compound = try XCTUnwrap(read)
            XCTAssertEqual(compound.related.count, 2)
            XCTAssertEqual(Set(compound.related.map(\.linkID)).count, 2)
            XCTAssertNotEqual(store.record(for: firstRow)?.remoteLinkID, store.record(for: secondRow)?.remoteLinkID)
            XCTAssertEqual(violations, [])
        }
    }

    func testAKeptCopyThatTakesNoFilesAndASharedSourceCopyNothing() async throws {
        for (name, reason) in [
            ("kept shared", ExactDuplicateKeepReason.relatedFileWithoutTwin),
            ("kept in an album", .albumRefusesFile), ("source shared", .shared),
        ] {
            server = EditScenarioServer()
            let setup = try copyingScenario(downloads: 0, uploads: 0)
            switch name {
            case "kept shared": server.share(setup.kept)
            case "kept in an album": server.fileIntoOwnAlbum(setup.kept)
            default:
                server.share(setup.kept)
                server.share(setup.source)
            }
            let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
            XCTAssertEqual(
                outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: reason]), name)
            for uid in [setup.kept, setup.source, setup.related] { XCTAssertEqual(state(of: uid), .active) }
            XCTAssertEqual(setup.remote.trashes, [])
        }
    }

    func testLowDataModeOrAnUnknownPathKeepsTheSourceWaitingWithoutDownloading() async throws {
        for determined in [true, false] {
            server = EditScenarioServer()
            let setup = try copyingScenario(downloads: 0, uploads: 0)
            let outcome = try await copyingFinder(
                setup.remote,
                network: {
                    LibraryNetworkState(isConstrained: determined, isDetermined: determined)
                }
            ).merge(try await onlyGroup(), keeping: setup.kept)
            XCTAssertEqual(
                outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .waitingForWiFi]))
            XCTAssertEqual(setup.remote.streamCount, 0)
            XCTAssertEqual(setup.remote.trashes, [])
            XCTAssertEqual(state(of: setup.source), .active)
            XCTAssertEqual(mergeJournal.pendingMerges(), [])
        }
    }

    func testCellularTransfersRecheckLowDataModeBeforeUploading() async throws {
        for constrained in [false, true] {
            server = EditScenarioServer()
            let setup = try copyingScenario(downloads: 1, uploads: constrained ? 0 : 1)
            let settings = CopyPolicySequence([false, constrained])
            let outcome = try await copyingFinder(
                setup.remote,
                network: { LibraryNetworkState(isConstrained: settings.next(), isExpensive: true) }
            ).merge(try await onlyGroup(), keeping: setup.kept)

            XCTAssertEqual(settings.reads, 2)
            XCTAssertEqual(setup.remote.downloadPolicies, [true])
            XCTAssertEqual(setup.remote.requests.map(\.allowsExpensiveNetwork), constrained ? [] : [true])
            XCTAssertEqual(
                outcome,
                .merged(
                    kept: setup.kept, trashed: constrained ? [] : [setup.source],
                    keptDuplicates: constrained ? [setup.source: .waitingForWiFi] : [:]))
            XCTAssertEqual(violations, [])
        }
    }

    func testARelatedFileMatchingTheOtherMainStillNeedsARelatedTwin() async throws {
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 1, 1))
        let bytes = Data("main and related bytes".utf8)
        let digest = try remote.digest(of: bytes, in: directory)
        let kept = server.seedLink(digest: digest)
        let source = server.seedLink(digest: digest)
        _ = try remote.seed(bytes, under: source, in: directory)
        server.setStoredDetails([orientation], of: kept)
        indexServer()

        let outcome = try await copyingFinder(remote).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [source], keptDuplicates: [:]))
        let read = try await server.compound(ofMainLink: kept.nodeID)
        let compound = try XCTUnwrap(read)
        XCTAssertEqual(compound.related.count, 1)
        XCTAssertEqual(compound.related.first?.contentHash, compound.main.contentHash)
        XCTAssertEqual(violations, [])
    }

    func testWrongStagedContentKeepsTheSourceBeforeUpload() async throws {
        let setup = try copyingScenario(uploads: 0)
        setup.remote.afterDownload = { file in
            try Data(repeating: 0x77, count: Data("source original".utf8).count).write(to: file)
        }
        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testAReportedUploadWithTheWrongServerHashCannotAuthorizeTrash() async throws {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        let wrong = digest("wrong bytes")
        setup.remote.uploadOverride = { request in base.seedLink(digest: wrong, main: request.mainPhotoUID) }
        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testUnavailableUploadRemovesOnlyItsCompletedOwnedDownload() async throws {
        let setup = try copyingScenario()
        setup.remote.unavailableUpload = true
        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(server.uploadRequestCount, 0)
    }

    func testRejectedDownloadNeverDeletesTheExistingDestination() async throws {
        let setup = try copyingScenario(uploads: 0)
        let preserved = Data("existing destination".utf8)
        setup.remote.beforeDownload = { file in try preserved.write(to: file) }
        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
        let destination = try XCTUnwrap(setup.remote.downloads.first)
        defer { try? FileManager.default.removeItem(at: destination) }
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(try Data(contentsOf: destination), preserved)
        XCTAssertEqual(setup.remote.streamCount, 0)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
    }

    func testRejectedDownloadPreservesDirectoryLiveSymlinkAndDanglingSymlinkEntries() async throws {
        for kind in 0..<3 {
            server = EditScenarioServer()
            let setup = try copyingScenario(uploads: 0)
            let target = directory.appendingPathComponent("rejected-target-\(kind)")
            let bytes = Data("unowned target".utf8)
            if kind == 1 { try bytes.write(to: target) }
            setup.remote.beforeDownload = { file in
                if kind == 0 {
                    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                    try bytes.write(to: file.appendingPathComponent("unowned"))
                } else {
                    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
                }
            }
            let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
            let destination = try XCTUnwrap(setup.remote.downloads.first)
            defer { try? FileManager.default.removeItem(at: destination) }
            XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
            if kind == 0 {
                XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("unowned")), bytes)
            } else {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path), target.path)
                if kind == 1 {
                    XCTAssertEqual(try Data(contentsOf: target), bytes)
                } else {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
                }
            }
            XCTAssertEqual(setup.remote.streamCount, 0)
            XCTAssertEqual(setup.remote.trashes, [])
            XCTAssertEqual(state(of: setup.source), .active)
        }
    }

    func testInsufficientOrUnknownCapacityStartsNoRelatedStream() async throws {
        let capacities: [Int64?] = [nil, 0]
        for free in capacities {
            server = EditScenarioServer()
            let transfer = ExactDuplicateRelatedFileTransfer(
                availableCapacity: { _ in free }, networkState: { .init() })
            let setup = try copyingScenario(uploads: 0, transfer: transfer)
            let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
            // Only a known shortfall names device storage; an unknown answer is a plain copy failure.
            let reason: ExactDuplicateKeepReason = free == nil ? .copyFailed : .deviceStorageFull
            XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: reason]))
            XCTAssertEqual(setup.remote.streamCount, 0)
            XCTAssertEqual(setup.remote.trashes, [])
            XCTAssertEqual(state(of: setup.source), .active)
            XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    func testAnUploadOutOfDeviceSpaceKeepsTheSourceForDeviceStorage() async throws {
        let setup = try copyingScenario()
        // The bridge reports an SDK out-of-space failure of the upload as this typed failure.
        setup.remote.beforeUpload = { _ in throw ExactDuplicateRelatedFileTransferError.copyFailed(.capacity) }

        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(
            outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .deviceStorageFull]))
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        XCTAssertEqual(server.uploadRequestCount, 0)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testEachBatchEmptiesTheOwnedStagingFolderBeforeItsFirstCopy() async throws {
        let setup = try copyingScenario()
        let folder = BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: directory)
        let outside = directory.appendingPathComponent("outside-staging", isDirectory: true)
        let outsideFile = outside.appendingPathComponent("must-stay")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("left-folder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: outsideFile)
        try Data("left".utf8).write(to: folder.appendingPathComponent("left-by-an-ended-process"))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link"), withDestinationURL: outside)

        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [setup.source], keptDuplicates: [:]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try Data(contentsOf: outsideFile), Data("outside".utf8))
        XCTAssertEqual(
            setup.remote.downloads.map { $0.deletingLastPathComponent().standardizedFileURL },
            [folder.standardizedFileURL])
    }

    func testAStagingFolderThatCannotBeEmptiedStartsNoCopy() async throws {
        let setup = try copyingScenario(downloads: 0, uploads: 0)
        let locked = BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: directory)
            .appendingPathComponent("locked", isDirectory: true)
        let left = locked.appendingPathComponent("left-by-an-ended-process")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("left".utf8).write(to: left)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }

        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.downloads, [])
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertTrue(FileManager.default.fileExists(atPath: left.path))
    }

    func testARunWithARegisteredCopyKeepsItsStagingAndStartsNoCopy() async throws {
        let setup = try copyingScenario(downloads: 0, uploads: 0)
        let group = try await onlyGroup()
        let staged = BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: directory)
            .appendingPathComponent("staged-by-the-running-copy")
        try FileManager.default.createDirectory(
            at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("in flight".utf8).write(to: staged)
        let run = ExactDuplicateMergeRun(members: group.members)
        let gate = FinderGate()
        let running = Task { try await run.copying { await gate.pass() } }
        defer { gate.open() }
        await gate.waitForArrival()

        let results = await copyingFinder(setup.remote).merge(requestsFor([(group, setup.kept)]), in: run)
        gate.open()
        try await running.value

        XCTAssertEqual(
            try results.first?.result.get(),
            .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(setup.remote.trashes, [])
    }

    func testAFullProtonAccountKeepsTheSourceForProtonStorage() async throws {
        let setup = try copyingScenario()
        let size = Int64(Data("source original".utf8).count)
        setup.remote.beforeUpload = { request in
            throw UploadError.accountStorageFull(request.name, requiredBytes: size, availableBytes: 0)
        }

        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)

        XCTAssertEqual(
            outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .protonStorageFull]))
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        XCTAssertEqual(server.uploadRequestCount, 0)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testCancelDuringRelatedUploadStopsBeforeTrashAndRemovesStaging() async throws {
        let setup = try copyingScenario()
        let gate = FinderGate()
        setup.remote.beforeUpload = { _ in await gate.pass() }
        let copying = copyingFinder(setup.remote)
        let group = try await onlyGroup()
        let task = Task { try await copying.merge(group, keeping: setup.kept) }
        defer { gate.open() }
        await gate.waitForArrival()
        XCTAssertEqual(setup.remote.requests.count, 1)
        task.cancel()
        gate.open()
        let result = await task.result
        if case .failure(let error) = result {
            XCTAssertTrue(error is CancellationError)
        } else {
            XCTFail("cancel must propagate")
        }
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    @MainActor
    func testStoppingMergeAllCancelsTheActiveRelatedCopyBeforeTrash() async throws {
        let setup = try copyingScenario()
        _ = try setup.remote.seed(Data("kept original".utf8), under: setup.kept, in: directory)
        server.setFavorite(true, of: setup.kept)
        indexServer()
        let gate = FinderGate()
        setup.remote.beforeUpload = { _ in await gate.pass() }
        let model = ExactDuplicatesModel(finder: copyingFinder(setup.remote))
        await model.load(checkAllGroups: true)
        let merge = Task { await model.mergeAll() }
        defer { gate.open() }
        await gate.waitForArrival()
        XCTAssertEqual(setup.remote.requests.count, 1)
        XCTAssertTrue(model.canStopMergeAll)

        model.stopMergeAll()
        gate.open()
        await merge.value

        XCTAssertEqual(setup.remote.trashes, [], "Stop must prevent this copy's source from reaching trash")
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(server.uploadRequestCount, 0, "Stop must cancel the held copy before transport commit")
        model.checkSummary(0, of: 1, retry: false)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor
    func testStoppingMergeAllLetsTheActiveNoCopyBatchFinishOnTheRealRoute() async throws {
        for pauses in [false, true] {
            server = EditScenarioServer()
            let pairs = (0..<5).map { i in (0..<2).map { _ in server.seedLink(digest: digest("stop-\(i)")) } }
            indexServer()
            let remote = CopyingDuplicateRemote(base: server)
            copyRemotes.append((remote, 0, 0))
            let gate = FinderGate()
            remote.beforeTrash = { await gate.pass() }
            let model = ExactDuplicatesModel(finder: copyingFinder(remote))
            await model.load(checkAllGroups: true)
            let merge = Task { await model.mergeAll() }
            defer { gate.open() }
            await gate.waitForArrival()

            XCTAssertEqual(mergeJournal.pendingMerges()?.count, 4)
            if pauses { model.pauseMerging() } else { model.stopMergeAll() }
            gate.open()
            await model.runningMergeWorkEnded()

            XCTAssertEqual(remote.trashes.count, 1)
            XCTAssertEqual(remote.trashes.first?.count, 4)
            XCTAssertEqual(pairs.filter { state(of: $0[1]) == .trashed }.count, 4)
            if pauses { model.resumeMerging() }
            await merge.value
            XCTAssertEqual(remote.trashes.map(\.count), pauses ? [4, 1] : [4])
            XCTAssertTrue(pairs.allSatisfy { state(of: $0[0]) == .active })
            XCTAssertEqual(mergeJournal.pendingMerges(), [])
            XCTAssertFalse(model.canStopMergeAll)
            XCTAssertFalse(model.isMerging)
        }
    }

    func testInTheBackgroundTheNextGroupWaitsWhileTheDeviceIsHotAndAStoppedRunStartsNone() async throws {
        let groups = (0..<10).map { index in (0..<2).map { _ in server.seedLink(digest: digest("group \(index)")) } }
        indexServer()
        let scanned = try await finder.duplicateGroups().groups
        let requests = try groups.map { copies in
            ExactDuplicateMergeRequest(
                group: try XCTUnwrap(scanned.first { $0.members.contains(copies[0]) }), kept: copies[0])
        }
        let device = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(executionOpportunity: .backgroundPermitted))
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 0, 0))
        var real = finder(remote: remote)
        real.runtimeState = device
        let run = ExactDuplicateMergeRun(members: groups.flatMap { $0 })
        remote.beforeTrash = { [unowned remote] in
            if remote.trashes.count == 1 { device.update { $0.thermalLevel = .serious } } else { run.stopCopies() }
        }
        let (finished, reports) = AsyncStream.makeStream(of: Int.self)
        run.beginBatch { reports.yield($0.groups) }
        let merge = Task { [real] in await real.merge(Array(requests.prefix(9)), in: run) }
        for await count in finished where count == 4 { break }

        _ = try await finder.merge([requests[9]]).first?.get()
        XCTAssertEqual(remote.trashes, [groups.prefix(4).map { $0[1] }], "the next window waits on a hot device")
        device.update { $0.thermalLevel = .nominal }
        let results = await merge.value
        XCTAssertEqual(remote.trashes.map(\.count), [4, 4])
        XCTAssertEqual(results.count, 8, "a group that did not run has no result")

        device.update { $0.memoryPressure = .critical }
        let idle = ExactDuplicateMergeRun(members: groups[8])
        let waiting = Task { [real] in await real.merge([requests[8]], in: idle) }
        while !idle.waitingForDevice { await Task.yield() }
        let empty = Task { [real] in try await real.excludingMerges {} }
        while real.mergeTurns.waiting == 0 { await Task.yield() }
        idle.stopCopies()
        try await empty.value
        let unstarted = await waiting.value
        XCTAssertTrue(unstarted.isEmpty)
        XCTAssertEqual(state(of: groups[8][1]), .active)

        device.update { $0.memoryPressure = .normal }
        // One upload covers every other copy. Even a read to skip the next upload must wait.
        for stop in [false, true] {
            let library = EditScenarioServer()
            server = library
            let copies = library.seedLinks(digests: Array(repeating: digest("with video"), count: 52))
            library.setStoredDetails([orientation], of: copies[0])
            let files = CopyingDuplicateRemote(base: library)
            copyRemotes.append((files, 1, 1))
            for copy in copies.dropFirst() {
                _ = try files.seed(Data("video".utf8), under: copy, in: directory)
            }
            indexServer()
            let large = try await marked(try await onlyGroup())
            let reads = VisibilityReadLog()
            let checker = CopyBoundaryChecker(
                base: library,
                visibilityRead: { if !device.snapshot().allowsDuplicateCheck { reads.record($0) } })
            files.afterUpload = { _ in
                device.update { if stop { $0.memoryPressure = .critical } else { $0.thermalLevel = .serious } }
            }
            var paced = finder(remote: files, checker: checker)
            paced.runtimeState = device
            let steady = ExactDuplicateMergeRun(members: copies)
            let ended = CopyEvidenceSwitch()
            let continued = Task { [paced] in
                defer { ended.set() }
                return await paced.merge(large, in: steady)
            }
            while !steady.waitingForDevice && !ended.isSet { await Task.yield() }
            XCTAssertTrue(steady.waitingForDevice)
            XCTAssertTrue(steady.hasRegisteredCopies, "Wait inside the current copy without restarting the group")
            if stop { steady.stopCopies() } else { steady.setPaused(true) }
            let held = await continued.value
            XCTAssertFalse(steady.hasRegisteredCopies)
            XCTAssertEqual(reads.calls.count, 0)
            XCTAssertTrue(files.trashes.isEmpty)
            device.update { $0.memoryPressure = .normal }
            if !stop {
                XCTAssertTrue(held.isEmpty, "A pause leaves the group pending")
                device.update { $0.thermalLevel = .nominal }
                steady.setPaused(false)
                _ = await paced.merge(large, in: steady)
                XCTAssertEqual(files.trashes.map(\.count), [50, 1])
            }
        }

        // Heat between the journal entry and the trash of a later request holds a large group. It continues once the
        // library confirms that the held copies stayed.
        for confirms in [true, false] {
            let library = EditScenarioServer()
            server = library
            library.seedLinks(digests: Array(repeating: digest("large"), count: 52))
            indexServer()
            let large = try await marked(try await onlyGroup())
            let heated = CopyEvidenceSwitch()
            let ended = CopyEvidenceSwitch()
            var paced = finder(
                mergeJournal: CopyStoppingJournal(
                    base: mergeJournal,
                    onRecord: {
                        guard !heated.isSet, library.links.contains(where: { $0.state == .trashed }) else { return }
                        heated.set()
                        device.update { $0.thermalLevel = .serious }
                        if !confirms { library.failNextVisibilityReads(20) }
                    }))
            paced.runtimeState = device
            paced.keptReadRetryDelay = .zero
            let steady = ExactDuplicateMergeRun(members: large[0].group.members)
            let continued = Task { [paced] in
                defer { ended.set() }
                return await paced.merge(large, in: steady)
            }
            while !steady.waitingForDevice && !ended.isSet { await Task.yield() }
            XCTAssertEqual(steady.waitingForDevice, confirms)
            XCTAssertEqual(library.links.filter { $0.state == .trashed }.count, 50)
            XCTAssertEqual(mergeJournal.pendingMerges()?.count, confirms ? 0 : 1)
            device.update { $0.thermalLevel = .nominal }
            let outcome = try await continued.value.first?.result.get()
            guard case .merged(_, let moved, let stayed) = outcome else { return XCTFail("Report the moved copies") }
            XCTAssertEqual(moved.count, confirms ? 51 : 50)
            XCTAssertEqual(stayed.count, confirms ? 0 : 1)
        }
    }

    @MainActor
    func testStoppingMergeAllDuringDownloadOrLateUploadJoinsCleanupBeforeWorkEnds() async throws {
        for lateUID in [false, true] {
            server = EditScenarioServer()
            let setup = try copyingScenario(uploads: lateUID ? 1 : 0)
            _ = try setup.remote.seed(Data("kept original".utf8), under: setup.kept, in: directory)
            server.setFavorite(true, of: setup.kept)
            indexServer()
            let gate = FinderGate()
            if lateUID {
                setup.remote.afterUpload = { _ in await gate.pass() }
            } else {
                setup.remote.beforeStream = { await gate.pass() }
            }
            defer { gate.open() }
            let model = ExactDuplicatesModel(finder: copyingFinder(setup.remote))
            await model.load(checkAllGroups: true)
            let merge = Task { await model.mergeAll() }
            await gate.waitForArrival()
            model.stopMergeAll()
            XCTAssertTrue(model.isMerging, "A noncooperative operation must join before the batch ends")
            XCTAssertTrue(setup.remote.downloads.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            let ended = Task { await model.runningMergeWorkEnded() }
            gate.open()
            await ended.value
            XCTAssertEqual(setup.remote.trashes, [])
            XCTAssertTrue(
                setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
                "Work-ended must join native staging cleanup, including a late committed UID")
            await merge.value
            XCTAssertEqual(state(of: setup.source), .active)
            XCTAssertEqual(state(of: setup.related), .active)
            XCTAssertEqual(server.uploadRequestCount, lateUID ? 1 : 0)
            XCTAssertEqual(mergeJournal.pendingMerges(), [])
        }
    }

    @MainActor
    func testRetirementStopsASingleGroupCopyWhenStopMergeAllIsUnavailable() async throws {
        let setup = try copyingScenario()
        _ = try setup.remote.seed(Data("kept original".utf8), under: setup.kept, in: directory)
        server.setFavorite(true, of: setup.kept)
        indexServer()
        let gate = FinderGate()
        setup.remote.beforeUpload = { _ in await gate.pass() }
        defer { gate.open() }
        let model = ExactDuplicatesModel(finder: copyingFinder(setup.remote))
        await model.load(checkAllGroups: true)
        let group = try XCTUnwrap(model.groups.first)
        let merge = Task { await model.merge(groupID: group.id) }
        await gate.waitForArrival()
        XCTAssertFalse(model.canStopMergeAll)

        model.retire()
        XCTAssertTrue(model.isMerging)
        gate.open()
        await model.runningMergeWorkEnded()
        await merge.value

        XCTAssertEqual(server.uploadRequestCount, 0)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertFalse(model.canMerge)
    }

    @MainActor
    func testMergeAllResumesWithFreshCopyOwnershipAfterStop() async throws {
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 4, 3))
        for name in ["first", "second"] {
            for index in 0..<2 {
                let uid = server.seedLink(digest: digest(name))
                _ = try remote.seed(Data("\(name) \(index)".utf8), under: uid, in: directory)
            }
        }
        indexServer()
        let gate = FinderGate()
        let checker = CopyBoundaryChecker(
            base: server,
            beforeVisibility: {
                guard remote.downloads.count == 3 else { return }
                await gate.pass()
                if Task.isCancelled { throw URLError(.cancelled) }
            })
        let model = ExactDuplicatesModel(finder: finder(remote: remote, checker: checker))
        remote.beforeUpload = { [unowned remote, unowned model] _ in
            if remote.requests.count == 1 { throw ExactDuplicateRelatedFileTransferError.copyFailed(.transfer) }
            if remote.requests.count == 2 { await model.stopMergeAll() }
        }
        await model.load(checkAllGroups: true)
        let groups = model.groups
        await model.mergeAll()
        XCTAssertEqual(remote.trashes, [])
        XCTAssertEqual(model.refusals[groups[0].id], .refused(.copyFailed))
        XCTAssertFalse(model.canMerge(containing: groups[0].kept))
        XCTAssertTrue(model.canMerge(containing: groups[1].kept))

        // The next Stop interrupts the visibility read after staging, before the upload.
        let retry = Task { await model.mergeAll() }
        await gate.waitForArrival()
        model.stopMergeAll()
        gate.open()
        await retry.value
        XCTAssertEqual(model.refusals[groups[0].id], .refused(.copyFailed))
        XCTAssertTrue(model.canMerge(containing: groups[1].kept))
        XCTAssertEqual(remote.trashes, [])
        await model.mergeAll()

        let source = try XCTUnwrap(groups[1].members.last)
        XCTAssertEqual(server.uploadRequestCount, 1)
        XCTAssertEqual(remote.trashes, [[source]])
        XCTAssertEqual(state(of: source), .trashed)
        XCTAssertTrue(remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor
    func testStopDuringThePostVerificationReadKeepsEveryUnsentSourceInAMixedGroup() async throws {
        let setup = try copyingScenario()
        _ = try setup.remote.seed(Data("kept original".utf8), under: setup.kept, in: directory)
        let noCopySource = server.seedLink(digest: digest("main"))
        indexServer()
        let gate = FinderGate()
        defer { gate.open() }
        let checker = CopyBoundaryChecker(base: server, beforeSuccessors: { await gate.pass() })
        let model = ExactDuplicatesModel(finder: finder(remote: setup.remote, checker: checker))
        await model.load(checkAllGroups: true)
        let merge = Task { await model.mergeAll() }
        await gate.waitForArrival()
        XCTAssertEqual(server.uploadRequestCount, 1, "The copy and its fresh verification have already completed")
        XCTAssertEqual(mergeJournal.pendingMerges(), [])

        model.stopMergeAll()
        gate.open()
        await merge.value

        XCTAssertTrue(setup.remote.trashes.isEmpty)
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertEqual(state(of: noCopySource), .active)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testAPauseBeforeSendingLeavesTheUnsentGroupsForResume() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        let requests = requestsFor([(groups[0], first.0), (groups[1], second.0)])
        let journal = CopyStoppingJournal(base: mergeJournal, onRecord: { run.setPaused(true) })
        let paused = await finder(mergeJournal: journal).merge(requests, in: run)

        XCTAssertTrue(paused.isEmpty, "a held group has no failure")
        XCTAssertTrue(trashCalls.isEmpty)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 2)
        run.setPaused(false)
        let resumed = await finder.merge(requests, in: run)
        XCTAssertEqual(resumed.map(\.id), groups.map(\.id))
        XCTAssertEqual([first.1, second.1].map(state), [.trashed, .trashed])
        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])

        for hot in [false, true] {
            server = EditScenarioServer()
            let setup = try copyingScenario(uploads: hot ? 0 : 1)
            let device = LibraryRuntimeState(
                initial: LibraryRuntimeSnapshot(executionOpportunity: .backgroundPermitted))
            var files = copyingFinder(setup.remote)
            files.runtimeState = device
            let group = try await marked(try await onlyGroup())
            let transfer = ExactDuplicateMergeRun(members: [setup.kept, setup.source])
            setup.remote.afterDownload = { _ in
                if hot { device.update { $0.thermalLevel = .serious } }
                transfer.setPaused(true)
            }
            let held = await files.merge(group, in: transfer)
            XCTAssertTrue(held.isEmpty)
            XCTAssertEqual(setup.remote.requests.count, hot ? 0 : 1, "Only a cool device finishes the staged file")
            XCTAssertTrue(setup.remote.trashes.isEmpty)
            if hot { continue }
            setup.remote.afterDownload = nil
            transfer.setPaused(false)
            _ = await files.merge(group, in: transfer)
            XCTAssertEqual(setup.remote.trashes, [[setup.source]])
        }
    }

    func testStopDuringJournalRecordingKeepsTheCopySourceAndReconcilesTheIntent() async throws {
        let setup = try copyingScenario()
        let mainHash = try XCTUnwrap(server.links.first { $0.linkID == setup.source.nodeID }?.contentHash)
        let relatedHash = try XCTUnwrap(server.links.first { $0.linkID == setup.related.nodeID }?.contentHash)
        let mainRow = row("stopped-main", names: setup.source.nodeID, contentHash: mainHash)
        let relatedRow = row("stopped-original", names: setup.related.nodeID, contentHash: relatedHash)
        let group = try await onlyGroup()
        let run = ExactDuplicateMergeRun(members: group.members)
        let journal = CopyStoppingJournal(base: mergeJournal, onRecord: { run.stopCopies() })
        let real = finder(remote: setup.remote, mergeJournal: journal)

        let results = await real.merge(requestsFor([(group, setup.kept)]), in: run)

        XCTAssertEqual(
            try results.first?.result.get(),
            .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyStopped]))
        XCTAssertEqual(server.uploadRequestCount, 1)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.flatMap(\.members).map(\.link), [setup.source.nodeID])
        // Stop came after the rows moved and before the trash: every row names an active copy with its bytes, the
        // kept photo and the verified twin under it.
        let read = try await server.compound(ofMainLink: setup.kept.nodeID)
        let twin = try XCTUnwrap(read?.related.first { $0.contentHash == relatedHash })
        let assertRows = { (moment: String) in
            for (source, link, hash) in [
                (mainRow, setup.kept.nodeID, mainHash), (relatedRow, twin.linkID, relatedHash),
            ] {
                let record = self.store.record(for: source)
                XCTAssertEqual(record?.remoteLinkID, link, moment)
                XCTAssertEqual(record?.contentHash, hash, moment)
                XCTAssertEqual(record?.provesUpload, true, moment)
                XCTAssertEqual(
                    self.state(of: PhotoUID(volumeID: setup.kept.volumeID, nodeID: link)), .active, moment)
            }
        }
        assertRows("after Stop")
        await real.resolvePendingMerges()
        XCTAssertEqual(mergeJournal.pendingMerges(), [], "Normal reconciliation retires the undispatched intent")
        assertRows("after the reconciliation")
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testTaskCancellationDuringJournalRecordingPreventsTheAlreadyVerifiedCopyTrash() async throws {
        let setup = try copyingScenario()
        let group = try await onlyGroup()
        let gate = FinderGate()
        let cancellation = CopyTaskCanceller()
        setup.remote.beforeUpload = { _ in await gate.pass() }
        let journal = CopyStoppingJournal(base: mergeJournal, onRecord: { cancellation.cancel() })
        let real = finder(remote: setup.remote, mergeJournal: journal)
        let requests = requestsFor([(group, setup.kept)])
        let task = Task { await real.merge(requests) }
        cancellation.register { task.cancel() }
        defer { gate.open() }
        await gate.waitForArrival()
        gate.open()
        let results = await task.value

        if case .failure(let error) = results.first {
            XCTAssertTrue(error is CancellationError)
        } else {
            XCTFail("Cancellation after the intent must not publish a merged receipt")
        }
        XCTAssertEqual(server.uploadRequestCount, 1)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(mergeJournal.pendingMerges()?.flatMap(\.members).map(\.link), [setup.source.nodeID])
        await real.resolvePendingMerges()
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testARevokedRunRejectsLateCopyRegistrationWithoutCallingTheOperation() async {
        let run = ExactDuplicateMergeRun(members: [])
        run.stopCopies()
        do {
            let _: Void = try await run.copying { XCTFail("A revoked run must never start a late operation") }
            XCTFail("Registration must reject the revoked run")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testOldCopyCompletionCannotClearReplacementRunOwnership() async throws {
        let old = ExactDuplicateMergeRun(members: [])
        let replacement = ExactDuplicateMergeRun(members: [])
        let oldGate = FinderGate()
        let replacementGate = FinderGate()
        defer {
            oldGate.open()
            replacementGate.open()
        }
        let first = Task {
            try await old.copying {
                await oldGate.pass()
                try Task.checkCancellation()
            }
        }
        await oldGate.waitForArrival()
        old.stopCopies()
        let second = Task {
            try await replacement.copying {
                await replacementGate.pass()
                try Task.checkCancellation()
            }
        }
        await replacementGate.waitForArrival()
        oldGate.open()
        if case .failure(let error) = await first.result {
            XCTAssertTrue(error is CancellationError)
        } else {
            XCTFail("Old copy must cancel")
        }
        XCTAssertFalse(replacement.copiesStopped)
        replacement.stopCopies()
        replacementGate.open()
        if case .failure(let error) = await second.result {
            XCTAssertTrue(error is CancellationError)
        } else {
            XCTFail("Replacement registration must remain cancellable")
        }
        XCTAssertTrue(old.copiesStopped)
    }

    func testCompletingOneCopyCannotUnregisterAnotherCopyInTheSameRun() async throws {
        let run = ExactDuplicateMergeRun(members: [])
        let firstGate = FinderGate()
        let secondGate = FinderGate()
        defer {
            firstGate.open()
            secondGate.open()
        }
        let first = Task { try await run.copying { await firstGate.pass() } }
        await firstGate.waitForArrival()
        let second = Task {
            try await run.copying {
                await secondGate.pass()
                try Task.checkCancellation()
            }
        }
        await secondGate.waitForArrival()
        firstGate.open()
        try await first.value

        run.stopCopies()
        secondGate.open()

        if case .failure(let error) = await second.result {
            XCTAssertTrue(error is CancellationError)
        } else {
            XCTFail("Completing the first registration must not remove the second task's cancellation owner")
        }
    }

    func testTwoDevicesCopyTheSameMissingFileWithAtMostOneHarmlessExtraTwin() async throws {
        let setup = try copyingScenario(downloads: 2, uploads: 2)
        _ = try setup.remote.seed(Data("kept original".utf8), under: setup.kept, in: directory)
        indexServer()
        let group = try await onlyGroup()
        let rendezvous = UploadTestBarrier(participantCount: 2)
        setup.remote.beforeUpload = { request in
            await rendezvous.arriveAndWait()
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: request.fileURL.path),
                "Each device retains its staged file while the other device starts")
        }
        // Separate devices do not share the staging folder that each merge clears.
        let devices = try (1...2).map { number in
            let folder = directory.appendingPathComponent("device-\(number)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let journal = ExactDuplicateMergeJournalFileStore(accountDataDirectory: folder)
            var device = finder(remote: setup.remote, mergeJournal: journal)
            device.relatedFileStagingParent = folder
            return device
        }
        let first = devices[0]
        let second = devices[1]

        async let a = first.merge(group, keeping: setup.kept)
        async let b = second.merge(group, keeping: setup.kept)
        let outcomes = try await [a, b]

        XCTAssertTrue(
            outcomes.contains { outcome in
                if case .merged(_, let trashed, _) = outcome { return trashed == [setup.source] }
                return false
            })
        let read = try await server.compound(ofMainLink: setup.kept.nodeID)
        let kept = try XCTUnwrap(read)
        let expected = EditScenarioServer.contentHash(
            try setup.remote.digest(of: Data("source original".utf8), in: directory))
        XCTAssertEqual(
            kept.related.filter { $0.contentHash == expected }.count, 2,
            "The controlled simultaneous re-read race permits exactly one harmless extra twin")
        XCTAssertEqual(kept.related.count, 3)
        XCTAssertEqual(state(of: setup.kept), .active)
        XCTAssertEqual(state(of: setup.source), .trashed)
        XCTAssertEqual(violations, [])
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testSharingThatAppearsDuringStagingPreventsTheUpload() async throws {
        for shareKept in [false, true] {
            server = EditScenarioServer()
            let setup = try copyingScenario(uploads: 0)
            let base = try XCTUnwrap(server)
            setup.remote.afterDownload = { _ in base.share(shareKept ? setup.kept : setup.source) }
            let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
            XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
            XCTAssertEqual(setup.remote.trashes, [])
            XCTAssertEqual(state(of: setup.source), .active)
            XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    func testAChangedSourceCompoundBeforeOrAfterUploadKeepsEverySourceFile() async throws {
        for afterUpload in [false, true] {
            server = EditScenarioServer()
            let setup = try copyingScenario(uploads: afterUpload ? 1 : 0)
            let base = try XCTUnwrap(server)
            let newDigest = digest("new related while copying")
            if afterUpload {
                setup.remote.afterUpload = { _ in _ = base.seedLink(digest: newDigest, main: setup.source) }
            } else {
                setup.remote.afterDownload = { _ in _ = base.seedLink(digest: newDigest, main: setup.source) }
            }
            let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
            XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
            XCTAssertEqual(setup.remote.trashes, [])
            XCTAssertEqual(state(of: setup.source), .active)
            let read = try await base.compound(ofMainLink: setup.source.nodeID)
            XCTAssertEqual(read?.related.count, 2)
            XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    func testAMissingFreshKeptNodeCannotTurnAnUploadReceiptIntoTrashPermission() async throws {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        setup.remote.afterUpload = { _ in base.loseNode(setup.kept) }
        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testSameNameOrQuotaRefusalNeverReplacesOrTrashesTheSource() async throws {
        for quota in [false, true] {
            server = EditScenarioServer()
            let setup = try copyingScenario()
            setup.remote.beforeUpload = { request in
                XCTAssertEqual(request.name, CopyingDuplicateRemote.metadata.filename)
                XCTAssertFalse(request.overrideExistingDraft)
                // Both authoritative server refusals use only the existing private typed failure route.
                if quota { throw URLError(.cannotWriteToFile) }
                throw ExactDuplicateRelatedFileTransferError.copyFailed(.transfer)
            }
            let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
            XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
            XCTAssertEqual(server.uploadRequestCount, 0)
            XCTAssertEqual(setup.remote.trashes, [])
            for uid in [setup.kept, setup.source, setup.related] { XCTAssertEqual(state(of: uid), .active) }
            XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    func testAReadOnlyScanAndRankingNeverStartsARelatedTransfer() async throws {
        let setup = try copyingScenario(downloads: 0, uploads: 0)
        let readOnly = copyingFinder(setup.remote)
        let scan = try await readOnly.duplicateGroups()
        await readOnly.rankMembers(of: scan.groups, ranked: { _ in })
        XCTAssertEqual(scan.groups.count, 1)
        XCTAssertEqual(setup.remote.streamCount, 0)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
    }

    func testAChangedKeyEpochDuringStagingRejectsTheCopyBeforeUpload() async throws {
        let setup = try copyingScenario(uploads: 0)
        let changed = CopyEvidenceSwitch()
        setup.remote.afterDownload = { _ in changed.set() }
        let checker = CopyBoundaryChecker(base: server, epoch: { changed.isSet ? "new-epoch" : "scenario-epoch" })
        let real = finder(remote: setup.remote, checker: checker)
        let outcome = try await real.merge(try await onlyGroup(), keeping: setup.kept)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testLocalOwnershipThatLosesUploadProofDuringCopyPreventsAllRowMovesAndTrash() async throws {
        let setup = try copyingScenario()
        let sourceHash = try XCTUnwrap(server.links.first { $0.linkID == setup.related.nodeID }?.contentHash)
        let owner = row("changing-copy-proof", names: setup.related.nodeID, contentHash: sourceHash)
        let manifest = try XCTUnwrap(store)
        var unproven = try XCTUnwrap(manifest.record(for: owner))
        unproven.outcome = nil
        let changed = unproven
        let completed = CopyEvidenceSwitch()
        let identities = CountingIdentityStore(base: manifest)
        setup.remote.afterUpload = { _ in completed.set() }
        // The snapshot must still contain the owner when its record loses proof, as in the #639 race.
        identities.afterOwnerSnapshot = {
            if completed.isSet { XCTAssertTrue(manifest.upsert(changed)) }
        }
        let outcome = try await finder(identities: identities, remote: setup.remote).merge(
            try await onlyGroup(), keeping: setup.kept)
        XCTAssertEqual(
            outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .neededByLocalSource]))
        XCTAssertEqual(manifest.record(for: owner)?.remoteLinkID, setup.related.nodeID)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testAnOwnedCleanupFailureKeepsTheSourceAndReportsOnlyCopyFailure() async throws {
        let setup = try copyingScenario(uploads: 0, transfer: failingCleanupTransfer)
        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    /// Staging whose writes and close both fail, so the copy can only end with a failed cleanup.
    private var failingCleanupTransfer: ExactDuplicateRelatedFileTransfer {
        ExactDuplicateRelatedFileTransfer(
            temporaryDirectory: FileManager.default.temporaryDirectory,
            availableCapacity: { _ in Int64.max }, networkState: { LibraryNetworkState() },
            stagingIO: .init(
                write: { _, _ in throw POSIXError(.EIO) },
                close: { handle in
                    try handle.close()
                    throw POSIXError(.EIO)
                }))
    }

    func testACancelledCopyWhoseStagingCleanupFailsCancelsTheMerge() async throws {
        let setup = try copyingScenario(uploads: 0, transfer: failingCleanupTransfer)
        let group = try await onlyGroup()
        let gate = FinderGate()
        setup.remote.beforeStream = { await gate.pass() }
        let copying = copyingFinder(setup.remote)
        let requests = requestsFor([(group, setup.kept)])
        let task = Task { await copying.merge(requests) }
        defer { gate.open() }
        await gate.waitForArrival()
        task.cancel()
        gate.open()
        let results = await task.value

        if case .failure(let error) = results.first {
            XCTAssertTrue(error is CancellationError, "\(error)")
        } else {
            XCTFail("A cancelled merge whose cleanup failed must not report a merged group: \(results)")
        }
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    @MainActor
    func testACancelledMergeAllWhoseStagingCleanupFailsCountsNoMergedGroup() async throws {
        let setup = try copyingScenario(uploads: 0, transfer: failingCleanupTransfer)
        _ = try setup.remote.seed(Data("kept original".utf8), under: setup.kept, in: directory)
        server.setFavorite(true, of: setup.kept)
        indexServer()
        let gate = FinderGate()
        setup.remote.beforeStream = { await gate.pass() }
        defer { gate.open() }
        let model = ExactDuplicatesModel(finder: copyingFinder(setup.remote))
        await model.load(checkAllGroups: true)
        let merge = Task { await model.mergeAll() }
        await gate.waitForArrival()

        merge.cancel()
        gate.open()
        await merge.value

        model.checkSummary(0, of: 1, retry: false)
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
    }

    func testAFileCopiedForAnEarlierSourceSkipsTheNextDownload() async throws {
        let setup = try copyingScenario()
        let otherSource = server.seedLink(digest: digest("main"))
        _ = try setup.remote.seed(Data("source original".utf8), under: otherSource, in: directory)
        indexServer()
        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: setup.kept)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [setup.source, otherSource], keptDuplicates: [:]))
        let read = try await server.compound(ofMainLink: setup.kept.nodeID)
        XCTAssertEqual(read?.related.count, 1)
        XCTAssertEqual(violations, [])
        XCTAssertTrue(setup.remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testARelatedFileAttachedToAnEarlierSourceDuringALaterCopyKeepsThatSource() async throws {
        let (setup, second, outcome) = try await twoSourceCopyWithHeldSecondUpload { setup in
            _ = try setup.remote.seed(Data("attached meanwhile".utf8), under: setup.source, in: self.directory)
        }

        XCTAssertEqual(
            outcome,
            .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed, second: .copyFailed]))
        XCTAssertEqual(state(of: setup.source), .active)
        XCTAssertEqual(state(of: setup.related), .active)
        XCTAssertEqual(state(of: second), .active)
        XCTAssertEqual(violations, [])
    }

    func testTwoSourcesThatStayUnchangedDuringALaterCopyAreBothTrashed() async throws {
        let (setup, second, outcome) = try await twoSourceCopyWithHeldSecondUpload { _ in }

        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [setup.source, second], keptDuplicates: [:]))
        let read = try await server.compound(ofMainLink: setup.kept.nodeID)
        XCTAssertEqual(read?.related.count, 2)
        XCTAssertEqual(violations, [])
    }

    private typealias CopySetup = (kept: PhotoUID, source: PhotoUID, related: PhotoUID, remote: CopyingDuplicateRemote)

    /// Two sources own different related files. The second upload waits until `meanwhile` ran.
    private func twoSourceCopyWithHeldSecondUpload(
        meanwhile: (CopySetup) throws -> Void
    ) async throws -> (setup: CopySetup, second: PhotoUID, outcome: ExactDuplicateMergeOutcome) {
        let setup = try copyingScenario(downloads: 2, uploads: 2)
        let second = server.seedLink(digest: digest("main"))
        let secondBytes = Data("second original".utf8)
        _ = try setup.remote.seed(secondBytes, under: second, in: directory)
        indexServer()
        let secondDigest = try setup.remote.digest(of: secondBytes, in: directory)
        let gate = FinderGate()
        defer { gate.open() }
        setup.remote.beforeUpload = { request in
            if request.expectedSHA1 == secondDigest { await gate.pass() }
        }
        let group = try await onlyGroup()
        let copying = copyingFinder(setup.remote)
        let kept = setup.kept
        let merging = Task { try await copying.merge(group, keeping: kept) }
        await gate.waitForArrival()
        try meanwhile(setup)
        gate.open()
        return (setup, second, try await merging.value)
    }

    func testASourceThatLeavesTheLibraryAfterItsUploadStaysUntrashed() async throws {
        let (setup, outcome) = try await copyWithAContextChangeAfterTheUpload { server, _, source in
            server.setVisibility(
                RemoteLinkVisibility(isActive: false, mainPhotoLinkID: nil, trashTime: 1), for: source.nodeID)
        }
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
    }

    func testAKeptPhotoThatLeavesTheLibraryAfterTheUploadKeepsTheSource() async throws {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        let kept = setup.kept
        // Once the kept photo leaves, the second file must stay with the source alone.
        _ = try setup.remote.seed(Data("another original".utf8), under: setup.source, in: directory)
        indexServer()
        setup.remote.afterUpload = { _ in
            base.setVisibility(
                RemoteLinkVisibility(isActive: false, mainPhotoLinkID: nil, trashTime: 1), for: kept.nodeID)
        }

        let outcome = try await copyingFinder(setup.remote).merge(try await onlyGroup(), keeping: kept)

        let read = try await base.compound(ofMainLink: kept.nodeID)
        XCTAssertEqual(read?.related.count, 1)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
    }

    func testDetailsThatChangeAfterTheUploadKeepTheSource() async throws {
        let (setup, outcome) = try await copyWithAContextChangeAfterTheUpload { server, _, source in
            server.setFingerprint(ExactDuplicateFingerprint(captureTime: Date(timeIntervalSince1970: 5)), of: source)
        }
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
    }

    func testASourceMainThatChangesAfterTheUploadKeepsTheSource() async throws {
        let (setup, outcome) = try await copyWithAContextChangeAfterTheUpload(changedMain: \.source)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
    }

    func testAKeptMainThatChangesAfterTheUploadKeepsTheSource() async throws {
        let (setup, outcome) = try await copyWithAContextChangeAfterTheUpload(changedMain: \.kept)
        XCTAssertEqual(outcome, .merged(kept: setup.kept, trashed: [], keptDuplicates: [setup.source: .copyFailed]))
        XCTAssertEqual(setup.remote.trashes, [])
        XCTAssertEqual(state(of: setup.source), .active)
    }

    /// The copy uploads its file; then one fact that the fresh verification checks changes.
    private func copyWithAContextChangeAfterTheUpload(
        changedMain: KeyPath<(kept: PhotoUID, source: PhotoUID), PhotoUID>? = nil,
        change: @escaping @Sendable (EditScenarioServer, PhotoUID, PhotoUID) -> Void = { _, _, _ in }
    ) async throws -> (setup: CopySetup, outcome: ExactDuplicateMergeOutcome) {
        let setup = try copyingScenario()
        let base = try XCTUnwrap(server)
        let uploaded = CopyEvidenceSwitch()
        let (kept, source) = (setup.kept, setup.source)
        setup.remote.afterUpload = { _ in
            change(base, kept, source)
            uploaded.set()
        }
        let changedLink = changedMain.map { (kept: kept, source: source)[keyPath: $0].nodeID }
        var checker = CopyBoundaryChecker(base: base)
        checker.compoundRewrite = { linkID, read in
            guard uploaded.isSet, linkID == changedLink, let read else { return read }
            let main = UploadRemoteCompound.File(
                linkID: read.main.linkID, contentHash: "changed after the upload", nameHash: read.main.nameHash,
                mimeType: read.main.mimeType)
            return UploadRemoteCompound(
                main: main, related: read.related, tags: read.tags, externalIdentifier: read.externalIdentifier,
                captureDate: read.captureDate, modificationDate: read.modificationDate)
        }
        var real = finder(remote: setup.remote, checker: checker)
        real.copyNetwork = { LibraryNetworkState() }
        return (setup, try await real.merge(try await onlyGroup(), keeping: setup.kept))
    }

    // MARK: - Groups

    func testGroupsHoldOnlyActiveMainsOfTheOwnLibraryInTheCurrentKeyEpoch() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        let trashed = server.seedLink(digest: digest("a"))
        server.personTrash(trashed)
        let otherMain = server.seedLink(digest: digest("x"))
        _ = server.seedLink(digest: digest("a"), main: otherMain)
        let large = (0..<3).map { _ in server.seedLink(digest: digest("d")) }
        let earlierKeyA = server.seedLink(digest: digest("b"))
        let earlierKeyB = server.seedLink(digest: digest("b"))
        let current = server.links.filter { ![earlierKeyA.nodeID, earlierKeyB.nodeID].contains($0.linkID) }
        XCTAssertTrue(
            store.seedRemoteContentIndex(
                current.map {
                    UploadRemoteContentIndexRecord(
                        contentHash: $0.contentHash, hashKeyEpoch: epoch, remoteLinkID: $0.linkID)
                }
                    // A photo of a shared album lives in another volume, which the server of the own library does
                    // not answer for.
                    + [.init(contentHash: hash("a"), hashKeyEpoch: epoch, remoteLinkID: "shared-link")],
                unresolvedIssues: [], hashKeyEpoch: epoch, checkpoint: .init(eventID: "event-1", refreshedAt: Date())))
        for link in [earlierKeyA, earlierKeyB] {
            XCTAssertTrue(
                store.upsertRemoteContentRecord(
                    .init(contentHash: hash("b"), hashKeyEpoch: "earlier-epoch", remoteLinkID: link.nodeID)))
        }

        let scan = try await finder.duplicateGroups()

        XCTAssertEqual(scan.coverage, .complete)
        XCTAssertEqual(
            scan.groups,
            [
                ExactDuplicateGroup(contentHash: hash("d"), hashKeyEpoch: epoch, members: large),
                ExactDuplicateGroup(contentHash: hash("a"), hashKeyEpoch: epoch, members: [first, second]),
            ])

        server.setVisibility(
            .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 123), for: first.nodeID)
        let outcome = try await finder.merge(try XCTUnwrap(scan.groups.last), keeping: first)
        XCTAssertEqual(outcome, .skipped(.keptLeftLibrary))
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testAnIndexThatIsNotBuiltOrIncompleteReportsItsStateAndStillFindsExactGroups() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        for link in [first, second] {
            XCTAssertTrue(
                store.upsertRemoteContentRecord(
                    .init(contentHash: hash("a"), hashKeyEpoch: epoch, remoteLinkID: link.nodeID)))
        }
        let expected = [ExactDuplicateGroup(contentHash: hash("a"), hashKeyEpoch: epoch, members: [first, second])]

        let unbuilt = try await finder.duplicateGroups()
        XCTAssertEqual(unbuilt.coverage, .indexing)
        XCTAssertEqual(unbuilt.groups, expected)

        let records = server.links.map {
            UploadRemoteContentIndexRecord(contentHash: $0.contentHash, hashKeyEpoch: epoch, remoteLinkID: $0.linkID)
        }
        let issues = (1...3).map {
            UploadRemoteContentIndexIssue(
                remoteLinkID: "unreadable-\($0)", reason: .decryptFailure, firstObservedAt: date(0),
                lastObservedAt: date(0), lastRepairAttemptAt: nil, indexGeneration: "event-1")
        }
        XCTAssertTrue(
            store.seedRemoteContentIndex(
                records, unresolvedIssues: issues, hashKeyEpoch: epoch,
                checkpoint: .init(eventID: "event-1", refreshedAt: Date())))
        let degraded = try await finder.duplicateGroups()
        XCTAssertEqual(degraded.coverage, .incomplete(unresolvedCount: 3))
        XCTAssertEqual(degraded.groups, expected)

        indexServer()
        let completeCoverage = try await finder.duplicateGroups().coverage
        XCTAssertEqual(completeCoverage, .complete)
    }

    func testTheScanReadsTheCoverageFromTheIndexAndNeverWaitsForTheBuildOfTheBackup() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        indexServer()
        // The health read of the backend refreshes the index first, so it waits for a running build of the backup.
        server.indexHealth = .unavailable

        let scan = try await finder.duplicateGroups()

        XCTAssertEqual(scan.coverage, .complete)
        XCTAssertEqual(scan.groups.map(\.members), [[first, second]])
        XCTAssertEqual(server.indexBuilds, 0, "a scan builds nothing")
    }

    func testPrepareIndexBuildsAMissingIndexWithTheBuildOfTheBackupAndTheNextScanFindsTheGroups() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        let records = server.links.map {
            UploadRemoteContentIndexRecord(contentHash: $0.contentHash, hashKeyEpoch: epoch, remoteLinkID: $0.linkID)
        }
        let unbuilt = try await finder.duplicateGroups()
        XCTAssertEqual(unbuilt, ExactDuplicateScan(groups: [], coverage: .indexing))
        let store = try XCTUnwrap(store)
        server.indexBuild = { [epoch] progress in
            await progress(.init(phase: .indexing, completed: 1, total: 2))
            _ = store.seedRemoteContentIndex(
                records, unresolvedIssues: [], hashKeyEpoch: epoch,
                checkpoint: .init(eventID: "event-1", refreshedAt: Date()))
            await progress(.init(phase: .ready))
        }
        let reported = ProgressLog()

        let changed = try await finder.prepareIndex { await reported.append($0) }

        XCTAssertTrue(changed)
        XCTAssertEqual(server.indexBuilds, 1, "the backup's build runs through its resolver")
        let steps = await reported.steps
        XCTAssertEqual(steps, [.init(phase: .indexing, completed: 1, total: 2), .init(phase: .ready)])
        let built = try await finder.duplicateGroups()
        XCTAssertEqual(built.coverage, .complete)
        XCTAssertEqual(built.groups.map(\.members), [[first, second]])

        server.indexBuild = nil
        let unchanged = try await finder.prepareIndex { _ in }
        XCTAssertFalse(unchanged, "a build that changes nothing needs no new scan")
    }

    // MARK: - Keep order

    func testKeepOrderRanksOwnAlbumThenFavoriteThenCaptureDateThenLinkIDAndNeverTheManifest() {
        let small = PhotoUID(volumeID: "vol", nodeID: "link-0001")
        let large = PhotoUID(volumeID: "vol", nodeID: "link-0002")
        func facts(
            album: Bool = false, favorite: Bool = false, manifest: Bool = false, captured: Date? = nil
        ) -> ExactDuplicateKeepFacts {
            .init(isInOwnAlbum: album, isFavorite: favorite, isNamedByManifest: manifest, captureDate: captured)
        }
        func kept(_ smallFacts: ExactDuplicateKeepFacts, _ largeFacts: ExactDuplicateKeepFacts) -> PhotoUID? {
            ExactDuplicateFinder.keepOrder([small, large], facts: [small: smallFacts, large: largeFacts]).first
        }

        XCTAssertEqual(
            kept(facts(favorite: true, manifest: true, captured: date(0)), facts(album: true, captured: date(9))),
            large, "an own album outranks every later fact")
        XCTAssertEqual(
            kept(facts(manifest: true, captured: date(0)), facts(favorite: true, captured: date(9))), large,
            "a favorite outranks the manifest and the capture date")
        XCTAssertEqual(
            kept(facts(captured: date(0)), facts(manifest: true, captured: date(9))), small,
            "the photo that this device backs up does not rank: other devices back up other copies")
        XCTAssertEqual(
            kept(
                .init(
                    isInOwnAlbum: true, isFavorite: true, isNamedByManifest: false, captureDate: date(0),
                    isShared: true),
                .init(
                    isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: date(9),
                    isInSharedAlbum: true)),
            small, "a photo that the person shares ranks first")
        XCTAssertEqual(
            kept(
                .init(isInOwnAlbum: true, isFavorite: true, isNamedByManifest: false, captureDate: date(0)),
                .init(
                    isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: date(9),
                    isInSharedAlbum: true)),
            large, "a photo in a shared album outranks an own album and a favorite")
        XCTAssertEqual(kept(facts(captured: date(9)), facts(captured: date(0))), large, "the earliest capture wins")
        XCTAssertEqual(kept(facts(), facts(captured: date(9))), large, "a known capture date outranks a missing one")
        XCTAssertEqual(kept(facts(captured: date(0)), facts(captured: date(0))), small, "the smallest link ID decides")
    }

    func testTheMergeKeepsTheCopyInASharedAlbumThatTheRankingPreselects() async throws {
        let plain = server.seedLink(digest: digest("a"))
        let inSharedAlbum = server.seedLink(digest: digest("a"))
        let inOwnAlbum = server.seedLink(digest: digest("a"))
        server.fileIntoSharedAlbum(inSharedAlbum)
        server.fileIntoOwnAlbum(inOwnAlbum)
        indexServer()
        let group = try await onlyGroup()

        let ranked = await finder.rankedMembers(of: [group])
        XCTAssertEqual(ranked[hash("a")]?.first, inSharedAlbum)
        let request = ExactDuplicateMergeRequest(group: group, kept: inSharedAlbum)
        let outcome = try await finder.merge([request])[0].get()

        XCTAssertEqual(
            outcome, .merged(kept: inSharedAlbum, trashed: [plain, inOwnAlbum], keptDuplicates: [:]),
            "no copy leaves a shared album, and the group leaves the list")
        XCTAssertEqual(state(of: inSharedAlbum), .active)
    }

    func testRankedMembersReadTheFactsOfEveryMember() async throws {
        let earliest = server.seedLink(digest: digest("a"), captureTime: date(0))
        let manifest = server.seedLink(digest: digest("a"), captureTime: date(5))
        let favorite = server.seedLink(digest: digest("a"), captureTime: date(5))
        let album = server.seedLink(digest: digest("a"), captureTime: date(5))
        try await server.markFavorite([favorite])
        try await server.addPhotos([album], toOwnAlbum: "own-album")
        row("asset-1", names: manifest.nodeID, contentHash: hash("a"))
        indexServer()

        let group = try await onlyGroup()
        let ranked = await finder.rankedMembers(of: [group])

        XCTAssertEqual(ranked, [hash("a"): [album, favorite, earliest, manifest]])
    }

    func testTheRankingReadsOneNodeForEachMemberAndTheMergeRechecksTheManifest() async throws {
        let members = (0..<4).map { _ in server.seedLink(digest: digest("a")) }
        for (index, member) in members.enumerated() {
            row("asset-\(index)", names: member.nodeID, contentHash: hash("a"))
        }
        indexServer()
        let identities = CountingIdentityStore(base: store)
        let albums = CountingAlbums(base: server)
        let finder = finder(identities: identities, albums: albums)
        let group = try await onlyGroup()

        _ = await finder.rankedMembers(of: [group])
        XCTAssertEqual(identities.reads, CountingIdentityStore.Reads(single: 0, batch: 1))
        XCTAssertEqual(albums.reads, CountingAlbums.Reads(single: 0, batch: 0), "the node read gives the albums")
        XCTAssertEqual(server.readCounts.sharingMembers, 4, "one node read for each member")
        XCTAssertEqual(server.readCounts.albumMembers, 0)

        let outcome = try await finder.merge(group, keeping: members[0])
        XCTAssertEqual(outcome, .merged(kept: members[0], trashed: Array(members.dropFirst()), keptDuplicates: [:]))
        XCTAssertEqual(identities.reads, CountingIdentityStore.Reads(single: 0, batch: 3))
    }

    func testRankingWaitsForMemoryBeforeReadingFavoritesAndCanBeCancelled() async throws {
        let (groups, _) = try await threeGroups()
        let device = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(memoryPressure: .warning, executionOpportunity: .backgroundPermitted))
        let (events, signal) = AsyncStream.makeStream(of: Void.self)
        var reader = ExactDuplicateFinder(
            checker: server, resolver: UploadDedupePipeline(store: store, checker: server, replacementJournal: journal),
            index: store, identities: store, journal: journal, mergeJournal: mergeJournal,
            remote: server, albums: server,
            log: { [base = try XCTUnwrap(server)] _ in
                if device.snapshot().executionOpportunity == .foregroundActive, base.readCounts.favorites == 0 {
                    XCTFail("Opening the screen must not wait for cooling")
                    device.update { $0.memoryPressure = .normal }
                }
                signal.yield(())
            })
        reader.runtimeState = device
        let task = Task { [reader] in
            defer { signal.finish() }
            await reader.rankMembers(of: groups) { _ in XCTFail("No page before memory recovers") }
        }
        for await _ in events { break }
        task.cancel()
        await task.value
        XCTAssertEqual(server.readCounts.favorites, 0)
        device.update { $0.executionOpportunity = .foregroundActive }
        let ranked = await reader.rankedMembers(of: groups)
        XCTAssertEqual(ranked.count, groups.count)
    }

    func testTheRankingPageCarriesTheFactsAndTheSizeOfEachMemberFromTheSameReads() async throws {
        let album = server.seedLink(digest: digest("a"), captureTime: date(5))
        let manifest = server.seedLink(digest: digest("a"), captureTime: date(0))
        let shared = server.seedLink(digest: digest("a"), captureTime: date(9))
        try await server.markFavorite([album])
        try await server.addPhotos([album], toOwnAlbum: "own-album")
        server.share(shared)
        server.makeDetailsUnreadable(of: shared)
        server.setNodeSize(4_200, of: album)
        server.setNodeSize(4_300, of: shared)
        row("asset-1", names: manifest.nodeID, contentHash: hash("a"))
        indexServer()
        let identities = CountingIdentityStore(base: store)
        let albums = CountingAlbums(base: server)
        let finder = finder(identities: identities, albums: albums)
        let group = try await onlyGroup()
        let favoritesBefore = server.readCounts.favorites

        let pages = PageCollector()
        await finder.rankMembers(of: [group]) { await pages.add($0) }

        let collected = await pages.pages
        let page = try XCTUnwrap(collected.first)
        let facts = try XCTUnwrap(page.facts[hash("a")])
        XCTAssertEqual(page.storedDetails[hash("a")]?[album], [], "an empty set is a complete read")
        XCTAssertNil(page.storedDetails[hash("a")]?[shared], "unreadable stored fields remain unknown")
        XCTAssertEqual(
            facts[album],
            ExactDuplicateKeepFacts(
                isInOwnAlbum: true, isFavorite: true, isNamedByManifest: false, captureDate: nil))
        XCTAssertEqual(
            facts[manifest],
            ExactDuplicateKeepFacts(
                isInOwnAlbum: false, isFavorite: false, isNamedByManifest: true, captureDate: nil),
            "a date that only this device knows does not rank")
        XCTAssertEqual(facts[shared]?.isShared, true)
        XCTAssertEqual(
            page.memberByteSizes[hash("a")], [album: 4_200, shared: 4_300], "a node without a size has none")
        XCTAssertEqual(server.readCounts.sharingMembers, 3, "still one node read for each member")
        XCTAssertEqual(server.readCounts.albumMembers, 0)
        XCTAssertEqual(server.readCounts.favorites - favoritesBefore, 1, "one favorites listing")
        XCTAssertEqual(identities.reads, CountingIdentityStore.Reads(single: 0, batch: 1))
        XCTAssertEqual(albums.reads, CountingAlbums.Reads(single: 0, batch: 0))
    }

    func testTheRankingPageCarriesTheMetadataOfEveryMemberAndAReadWithoutAMemberRanksNothing() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        let third = server.seedLink(digest: digest("a"))
        server.setFingerprint(described, of: first)
        server.setFingerprint(bare, of: second)
        indexServer()
        let group = try await onlyGroup()

        let pages = PageCollector()
        await finder.rankMembers(of: [group]) { await pages.add($0) }
        let collected = await pages.pages
        let page = try XCTUnwrap(collected.first)
        XCTAssertEqual(
            page.fingerprints[group.id], [first: described, second: bare, third: ExactDuplicateFingerprint()])

        // A read that leaves a member out proves nothing about its metadata, so the group keeps its fallback order.
        let partial = ExactDuplicateFinder(
            checker: server, resolver: UploadDedupePipeline(store: store, checker: server, replacementJournal: journal),
            index: store, identities: store, journal: journal, mergeJournal: mergeJournal,
            remote: MemberDroppingRemote(base: server, drop: third), albums: server)
        let partialPages = PageCollector()
        await partial.rankMembers(of: [group]) { await partialPages.add($0) }
        let partialCollected = await partialPages.pages
        let partialPage = try XCTUnwrap(partialCollected.first)
        XCTAssertNil(partialPage.members[group.id])
        XCTAssertNil(partialPage.fingerprints[group.id])
    }

    func testTagConnectionLossLeavesTheReadDetailsAndTheTagsUnchecked() async throws {
        let first = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("a"))
        server.setFingerprint(described, of: first)
        indexServer()
        let group = try await onlyGroup()
        let pages = PageCollector()
        let reader = finder(checker: CopyBoundaryChecker(base: server, tagReadOffline: true))
        await reader.rankMembers(of: [group]) { await pages.add($0) }
        let collected = await pages.pages
        let page = try XCTUnwrap(collected.first)
        XCTAssertTrue(page.connectionLost)
        XCTAssertEqual(page.fingerprints[group.id]?[first], described)
        XCTAssertTrue(page.checkedRawTagMembers.isEmpty)
    }

    func testASingleGroupRanksAfterItsPageReadFailsOnce() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        server.failNextNodeRead()

        let ranked = await finder.rankedMembers(of: [group])

        XCTAssertEqual(ranked, [group.id: [first, second]])
        XCTAssertEqual(server.readCounts.nodeCalls, 2)
    }

    func testASharedMemberIsKeptFirstAndAMissingNodeLeavesOnlyItsGroupInTheFallbackOrder() async throws {
        let album = server.seedLink(digest: digest("a"), captureTime: date(0))
        let shared = server.seedLink(digest: digest("a"), captureTime: date(5))
        try await server.markFavorite([album])
        try await server.addPhotos([album], toOwnAlbum: "own-album")
        server.share(shared)
        let lost = server.seedLink(digest: digest("b"), captureTime: date(9))
        let other = server.seedLink(digest: digest("b"), captureTime: date(1))
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        let pages = PageCollector()
        await finder.rankMembers(of: groups) { await pages.add($0) }
        let all = await pages.pages
        let page = try XCTUnwrap(all.first)
        XCTAssertEqual(
            page.members, [hash("a"): [shared, album], hash("b"): [lost, other]],
            "link IDs decide when the server has no capture date")
        XCTAssertEqual(
            page.fingerprints.mapValues { Set($0.keys) }, [hash("a"): [shared, album], hash("b"): [other, lost]])
        XCTAssertEqual(server.readCounts.nodeCalls, 1, "one read for all groups of a page")
        let partial = finder(remote: MemberDroppingRemote(base: server, drop: lost, refuseOnRetry: shared))

        let ranked = await partial.rankedMembers(of: groups)

        XCTAssertEqual(ranked, [hash("a"): [shared, album]], "a trash would end the sharing, so it stays")
        XCTAssertEqual(server.readCounts.nodeCalls, 3, "only the incomplete group is read again")
        let fallback = await finder.fallbackMembers(of: groups)
        XCTAssertEqual(fallback[hash("b")], [other, lost], "the group of the missing node keeps the earliest photo")

        for index in 2..<ExactDuplicateFinder.rankingPageSize {
            for _ in 0..<2 { _ = server.seedLink(digest: digest("pair-\(index)")) }
        }
        indexServer()
        let full = try await finder.duplicateGroups().groups
        XCTAssertEqual(full.count, 24)
        for error: any Error in [
            UploadError.retryableBackend(code: 503, message: ""), URLError(.notConnectedToInternet),
        ] {
            server.failNextNodeRead(error)
            let stopped = PageCollector()
            let before = server.readCounts.nodeCalls
            await finder.rankMembers(of: full) { await stopped.add($0) }
            let answers = await stopped.pages
            XCTAssertEqual(answers.map(\.connectionLost), [error is URLError])
            XCTAssertEqual(answers.map(\.interruption), [error is URLError ? .network : .serviceTemporary])
            XCTAssertEqual(answers.map(\.members), [[:]])
            XCTAssertEqual(server.readCounts.nodeCalls - before, 1)
        }
        let survivors = await partial.rankedMembers(of: full)
        XCTAssertEqual(survivors.count, 23)
        XCTAssertNil(survivors[hash("b")])
    }

    @MainActor
    func testEachGroupGetsItsSizeFromTheManifestOrTheNodeWhenKnown() async throws {
        let manifest = (0..<3).map { _ in server.seedLink(digest: digest("manifest")) }
        let node = (0..<2).map { _ in server.seedLink(digest: digest("node")) }
        _ = (0..<2).map { _ in server.seedLink(digest: digest("unknown")) }
        row("asset-1", names: manifest[0].nodeID, contentHash: hash("manifest"), fileSize: 4_000)
        server.setNodeSize(1_500, of: node[1])
        indexServer()

        let scan = try await finder.duplicateGroups()
        XCTAssertEqual(scan.byteSizes, [hash("manifest"): 4_000], "the scan reads sizes from the manifest only")

        let model = ExactDuplicatesModel(finder: finder)
        await model.load()
        let sizes = Dictionary(uniqueKeysWithValues: model.groups.map { ($0.id, $0.byteSize) })
        XCTAssertEqual(sizes[hash("manifest")], 4_000)
        XCTAssertEqual(sizes[hash("node")], 1_500, "the node read of the ranking gives the size")
        XCTAssertEqual(sizes[hash("unknown")] ?? nil, nil, "no size until it is known")
    }

    func testRelatedFilesOfAProvenCompoundAreNoCandidates() throws {
        let records = [
            UploadRemoteContentIndexRecord(contentHash: "original", hashKeyEpoch: epoch, remoteLinkID: "earlier-main"),
            UploadRemoteContentIndexRecord(contentHash: "original", hashKeyEpoch: epoch, remoteLinkID: "edit-original"),
            UploadRemoteContentIndexRecord(contentHash: "edited", hashKeyEpoch: epoch, remoteLinkID: "edit-main"),
            UploadRemoteContentIndexRecord(contentHash: "copy", hashKeyEpoch: epoch, remoteLinkID: "copy-1"),
            UploadRemoteContentIndexRecord(contentHash: "copy", hashKeyEpoch: epoch, remoteLinkID: "copy-2"),
        ]
        let compound = UploadRemoteAssetIndexRecord(
            externalIdentity: UploadBackupExternalIdentity(identifier: "cloud-1", revision: .init(rawValue: 1)),
            resourceCount: 2, remoteLinkIDs: ["edit-main", "edit-original"], hashKeyEpoch: epoch)
        XCTAssertTrue(
            store.seedRemoteContentIndex(
                records, remoteAssetRecords: [compound], unresolvedIssues: [], hashKeyEpoch: epoch,
                checkpoint: .init(eventID: "event-1", refreshedAt: Date())))

        XCTAssertEqual(store.remoteContentDuplicateGroups(hashKeyEpoch: epoch), ["copy": ["copy-1", "copy-2"]])
    }

    // MARK: - Merge

    func testMergeKeepsEverySharedDuplicateAndReadsTheSharingStateOfItsGroupOnly() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let sharedA = server.seedLink(digest: digest("a"))
        let sharedB = server.seedLink(digest: digest("a"))
        let plain = server.seedLink(digest: digest("a"))
        server.share(sharedA)
        server.share(sharedB)
        _ = server.seedLink(digest: digest("b"))
        _ = server.seedLink(digest: digest("b"))
        server.share(kept)
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        let group = try XCTUnwrap(groups.first { $0.contentHash == hash("a") })

        let outcome = try await finder.merge(group, keeping: kept)

        XCTAssertEqual(
            outcome, .merged(kept: kept, trashed: [plain], keptDuplicates: [sharedA: .shared, sharedB: .shared]))
        XCTAssertEqual(server.links.first { $0.linkID == sharedA.nodeID }?.state, .active)
        XCTAssertEqual(
            server.readCounts.sharingMembers, 11, "four during planning, four before trash, and three during recovery")
    }

    func testAMergeWhoseNodeReadFailsTrashesNothingAndCarriesNothingOver() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        server.decorate(duplicate)
        indexServer()
        let group = try await onlyGroup()
        server.loseNode(duplicate)
        let stepsBefore = server.steps.count

        let results = await finder.merge(requestsFor([(group, kept)]))

        guard case .failure = results[0] else { return XCTFail("expected a failure, got \(results[0])") }
        XCTAssertEqual(server.steps.count, stepsBefore, "no favorite, album, cover, or trash write")
        XCTAssertEqual(server.links.first { $0.linkID == duplicate.nodeID }?.state, .active)
    }

    func testAMergeWhoseCoverWriteFailsFailsBeforeTheTrashAndMovesNoRow() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        try await server.addPhotos([duplicate], toOwnAlbum: "own-album")
        server.setAlbumCover("own-album", to: duplicate)
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        server.share(kept)
        indexServer()
        server.failNextCoverWrite()

        let results = await finder.merge(requestsFor([(try await onlyGroup(), kept)]))

        guard case .failure = results[0] else { return XCTFail("expected a failure, got \(results[0])") }
        XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash") }, "nothing is trashed")
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, duplicate.nodeID, "the manifest row stays")
        XCTAssertEqual(server.albumCovers, ["own-album": duplicate.nodeID])
    }

    func testTheCarryOverReadsTheAlbumsOfTheDuplicatesFreshBeforeTheTrash() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        server.share(kept)
        indexServer()
        let albums = CachingAlbums(base: server)
        // An earlier read, for example of the album screen, cached the duplicate in no album.
        _ = try await albums.albums(containing: [duplicate])
        try await server.addPhotos([duplicate], toOwnAlbum: "own-album")

        let outcome = try await finder(albums: albums).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(
            server.links.first { $0.linkID == kept.nodeID }?.albums, [.init(volumeID: "vol", albumID: "own-album")],
            "the album added after the earlier read gets the kept photo")
    }

    func testSizesLeaveOutAHashThatOnlyRelatedFilesHold() throws {
        let records = [
            UploadRemoteContentIndexRecord(contentHash: "video", hashKeyEpoch: epoch, remoteLinkID: "video-1"),
            UploadRemoteContentIndexRecord(contentHash: "video", hashKeyEpoch: epoch, remoteLinkID: "video-2"),
            UploadRemoteContentIndexRecord(contentHash: "main-1", hashKeyEpoch: epoch, remoteLinkID: "live-1"),
            UploadRemoteContentIndexRecord(contentHash: "main-2", hashKeyEpoch: epoch, remoteLinkID: "live-2"),
            UploadRemoteContentIndexRecord(contentHash: "copy", hashKeyEpoch: epoch, remoteLinkID: "copy-1"),
            UploadRemoteContentIndexRecord(contentHash: "copy", hashKeyEpoch: epoch, remoteLinkID: "copy-2"),
        ]
        let compounds = (1...2).map { index in
            UploadRemoteAssetIndexRecord(
                externalIdentity: UploadBackupExternalIdentity(
                    identifier: "cloud-\(index)", revision: .init(rawValue: 1)),
                resourceCount: 2, remoteLinkIDs: ["live-\(index)", "video-\(index)"], hashKeyEpoch: epoch)
        }
        XCTAssertTrue(
            store.seedRemoteContentIndex(
                records, remoteAssetRecords: compounds, unresolvedIssues: [], hashKeyEpoch: epoch,
                checkpoint: .init(eventID: "event-1", refreshedAt: Date())))
        row("asset-video", names: "video-1", contentHash: "video", fileSize: 9_000)
        row("asset-copy", names: "copy-1", contentHash: "copy", fileSize: 500)

        XCTAssertEqual(store.remoteContentDuplicateSizes(hashKeyEpoch: epoch), ["copy": 500])
        XCTAssertEqual(store.remoteContentDuplicateGroups(hashKeyEpoch: epoch), ["copy": ["copy-1", "copy-2"]])
    }

    func testMergeMovesTheCoverOfAnOwnAlbumFromATrashedDuplicateToTheKeptPhoto() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        try await server.addPhotos([duplicate], toOwnAlbum: "own-album")
        server.setAlbumCover("own-album", to: duplicate)
        server.share(kept)
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(server.albumCovers, ["own-album": kept.nodeID])
        let actions = server.steps.map(\.action)
        let coverStep = try XCTUnwrap(actions.firstIndex(of: "cover own-album"))
        let trashStep = try XCTUnwrap(actions.firstIndex(of: "duplicate trash [\"\(duplicate.nodeID)\"]"))
        XCTAssertLessThan(coverStep, trashStep, "the album never shows a trashed cover")
    }

    func testMergeLeavesACoverThatIsTheKeptPhotoOrAnotherPhoto() async throws {
        for coverIsKept in [true, false] {
            server = EditScenarioServer()
            let kept = server.seedLink(digest: digest("a"))
            let duplicate = server.seedLink(digest: digest("a"))
            let other = server.seedLink(digest: digest("x"))
            try await server.addPhotos([kept, duplicate, other], toOwnAlbum: "own-album")
            let cover = coverIsKept ? kept : other
            server.setAlbumCover("own-album", to: duplicate)
            indexServer()
            let group = try await onlyGroup()
            let run = ExactDuplicateMergeRun(members: group.members)
            _ = try await run.covers(albums: server)
            server.setAlbumCover("own-album", to: cover)

            let results = await finder.merge(preselected(group, kept), in: run)
            XCTAssertEqual(try results[0].result.get(), .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))

            XCTAssertEqual(server.albumCovers, ["own-album": cover.nodeID], "cover is kept: \(coverIsKept)")
            XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("cover ") }, "cover is kept: \(coverIsKept)")
        }
    }

    func testMergeCarriesTheFavoriteAndOwnAlbumsToTheKeptPhotoBeforeTheTrash() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        server.decorate(duplicate, inSharedAlbum: false)
        server.share(kept)
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        let keptLink = try XCTUnwrap(server.links.first { $0.linkID == kept.nodeID })
        XCTAssertTrue(keptLink.favorite)
        XCTAssertEqual(keptLink.albums, [.init(volumeID: "vol", albumID: "own-album")])
        XCTAssertEqual(server.links.first { $0.linkID == duplicate.nodeID }?.state, .trashed)
        let actions = server.steps.map(\.action)
        let favoriteStep = try XCTUnwrap(actions.firstIndex(of: "mark favorite"))
        let albumStep = try XCTUnwrap(actions.firstIndex(of: "carry album own-album"))
        let trashStep = try XCTUnwrap(actions.firstIndex(of: "duplicate trash [\"\(duplicate.nodeID)\"]"))
        XCTAssertLessThan(favoriteStep, trashStep)
        XCTAssertLessThan(albumStep, trashStep)
        XCTAssertEqual(violations, [])
        let groupsAfter = try await finder.duplicateGroups().groups
        XCTAssertEqual(groupsAfter, [])
    }

    func testACopyInASharedAlbumStaysUnlessTheKeptPhotoIsInThatAlbumToo() async throws {
        for keptIsInTheAlbum in [false, true] {
            server = EditScenarioServer()
            let kept = server.seedLink(digest: digest("a"))
            let duplicate = server.seedLink(digest: digest("a"))
            server.decorate(duplicate)
            if keptIsInTheAlbum { server.decorate(kept) } else { server.share(kept) }
            indexServer()

            let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

            let own = SeriesAlbumReference(volumeID: "vol", albumID: "own-album")
            let shared = SeriesAlbumReference(volumeID: "shared-vol", albumID: "shared-album")
            XCTAssertEqual(
                server.links.first { $0.linkID == kept.nodeID }?.albums, keptIsInTheAlbum ? [own, shared] : [],
                "only own albums carry over")
            if keptIsInTheAlbum {
                XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
                XCTAssertEqual(state(of: duplicate), .trashed)
            } else {
                XCTAssertEqual(outcome, .merged(kept: kept, trashed: [], keptDuplicates: [duplicate: .shared]))
                XCTAssertEqual(state(of: duplicate), .active, "the shared album keeps its photo")
                XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash") }, "nothing is trashed")
            }
        }
    }

    func testAnUnreadableCopyRefusesTheSubmittedGroup() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let unreadable = server.seedLink(digest: digest("a"))
        let readable = server.seedLink(digest: digest("a"))
        let sharedAndUnreadable = server.seedLink(digest: digest("a"))
        server.makeDetailsUnreadable(of: unreadable)
        server.makeDetailsUnreadable(of: sharedAndUnreadable)
        server.share(sharedAndUnreadable)
        server.share(kept)
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(
            outcome,
            .merged(
                kept: kept, trashed: [],
                keptDuplicates: [
                    unreadable: .unreadable, sharedAndUnreadable: .shared, readable: .keptWithItsGroup,
                ]))
        XCTAssertEqual(state(of: unreadable), .active)
    }

    func testEqualMergeCannotTrashAStoredDetailThatTheChosenKeeperLacks() async throws {
        let otherSecond = StoredDetail(
            section: "Camera", field: "CaptureTime", value: Data(#"["2024-07-03T09:46:41.000Z"]"#.utf8))
        // In the last case only the photo list knows the dates, and they differ.
        for detail in [orientation, otherSecond, nil] {
            server = EditScenarioServer()
            let kept = server.seedLink(digest: digest("a"))
            let captureTime = detail == nil ? date(5) : date(20_000_000)
            let duplicate = server.seedLink(digest: digest("a"), captureTime: captureTime)
            let shown = detail == nil ? ExactDuplicateFingerprint(mimeType: "image/heic") : bare
            for copy in [kept, duplicate] { server.setFingerprint(shown, of: copy) }
            if let detail { server.setStoredDetails([detail], of: duplicate) }
            server.share(kept)
            indexServer()

            let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

            XCTAssertEqual(outcome, .merged(kept: kept, trashed: [], keptDuplicates: [duplicate: .differentDetails]))
            XCTAssertEqual(state(of: duplicate), .active)
        }
    }

    func testEqualMergeCannotTrashACopyWhenTheKeeperDetailsAreUnreadable() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        server.makeDetailsUnreadable(of: kept)
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .skipped(.keptUnreadable))
        XCTAssertEqual(state(of: duplicate), .active)
    }

    func testEqualMergeKeepsACopyWithAnUnsupportedCategory() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        server.setTags([10_000], of: duplicate)
        indexServer()

        _ = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(state(of: duplicate), .active)
    }

    func testMergeAddsTheCategoryTagsOfTheTrashedCopyToTheKeptPhotoBeforeTheTrash() async throws {
        let screenshots = PhotoTag.screenshots.rawValue
        let portraits = PhotoTag.portraits.rawValue
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let same = server.seedLink(digest: digest("b"))
        let sameDuplicate = server.seedLink(digest: digest("b"))
        server.setTags([portraits], of: kept)
        server.setTags([screenshots, portraits], of: duplicate)
        server.decorate(duplicate, inSharedAlbum: false)
        server.setTags([portraits], of: same)
        server.setTags([portraits], of: sameDuplicate)
        server.share(kept)
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        let group = try XCTUnwrap(groups.first { $0.members.contains(kept) })
        let sameGroup = try XCTUnwrap(groups.first { $0.members.contains(same) })

        let results = await finder.merge(requestsFor([(group, kept), (sameGroup, same)]))

        XCTAssertEqual(try results.map { try $0.get() }.count, 2)
        XCTAssertEqual(server.links.first { $0.linkID == kept.nodeID }?.tags, [screenshots, portraits])
        let actions = server.steps.map(\.action)
        XCTAssertEqual(actions.filter { $0.hasPrefix("add tags") }, ["add tags [\(screenshots)] \(kept.nodeID)"])
        let tagStep = try XCTUnwrap(actions.firstIndex { $0.hasPrefix("add tags") })
        let trashStep = try XCTUnwrap(actions.firstIndex { $0.hasPrefix("duplicate trash") })
        XCTAssertLessThan(tagStep, trashStep)
    }

    func testARowThatRecordsATrashedPhotoStaysAsItWasAfterTheMerge() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset", names: duplicate.nodeID, contentHash: hash("a"))
        let manifest = try XCTUnwrap(store)
        var record = try XCTUnwrap(manifest.record(for: source))
        record.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
        XCTAssertTrue(manifest.upsert(record))
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(
            manifest.record(for: source)?.outcome, "duplicateTrashed", "the trashed photo stays out of the backup")
        XCTAssertEqual(manifest.record(for: source)?.remoteLinkID, duplicate.nodeID)
    }

    func testMergeAddsTheKeptPhotoToEveryAlbumEvenWhenAStaleReadListsItThere() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        server.decorate(duplicate, inSharedAlbum: false)
        server.reportStaleAlbums([.init(volumeID: "vol", albumID: "own-album")], of: kept)
        server.share(kept)
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(
            server.links.first { $0.linkID == kept.nodeID }?.albums, [.init(volumeID: "vol", albumID: "own-album")],
            "the album keeps the photo after its duplicate leaves")
    }

    func testMergeRestoresTheDuplicatesWhenAnotherDeviceTrashesTheKeptPhotoMeanwhile() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        let keptSource = row("asset-2", names: kept.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        // The other device keeps `duplicate` and trashes `kept` while this device trashes `duplicate`.
        server.trashAfterDuplicateTrash = kept.nodeID

        let outcome = try await finder.merge(group, keeping: kept)

        XCTAssertEqual(outcome, .skipped(.keptLeftLibraryDuringMerge))
        XCTAssertEqual(server.links.first { $0.linkID == duplicate.nodeID }?.state, .active, "one copy stays")
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, duplicate.nodeID, "the row moves back")
        XCTAssertEqual(store.record(for: keptSource)?.remoteLinkID, duplicate.nodeID, "no row names a trashed photo")
        XCTAssertEqual(violations, [])
    }

    func testMergeReadsTheKeptPhotoAgainWhenItsReadAfterTheTrashFailsAndRestoresTheDuplicates() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        server.trashAfterDuplicateTrash = kept.nodeID
        server.failingVisibilityReadsAfterDuplicateTrash = 1
        var finder = finder()
        finder.keptReadRetryDelay = .zero

        let outcome = try await finder.merge(group, keeping: kept)

        XCTAssertEqual(outcome, .skipped(.keptLeftLibraryDuringMerge))
        XCTAssertEqual(server.links.first { $0.linkID == duplicate.nodeID }?.state, .active, "one copy stays")
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, duplicate.nodeID, "the row moves back")
        XCTAssertEqual(violations, [])
    }

    func testMergeThrowsWhenEveryReadOfTheKeptPhotoAfterTheTrashFails() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        server.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts
        var finder = finder()
        finder.keptReadRetryDelay = .zero
        let readsBefore = server.readCounts.visibility

        do {
            _ = try await finder.merge(group, keeping: kept)
            XCTFail("The merge cannot tell whether the kept photo stayed")
        } catch {}

        XCTAssertEqual(server.readCounts.visibility - readsBefore, 2 + ExactDuplicateFinder.keptReadAttempts)
        XCTAssertEqual(server.links.first { $0.linkID == duplicate.nodeID }?.state, .trashed)
    }

    func testMergeReadsTheKeptPhotoNoMoreAfterACancellation() async throws {
        let kept = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        server.failingVisibilityReadsAfterDuplicateTrash = 1
        server.visibilityErrorAfterDuplicateTrash = CancellationError()
        var finder = finder()
        finder.keptReadRetryDelay = .zero
        let readsBefore = server.readCounts.visibility

        do {
            _ = try await finder.merge(group, keeping: kept)
            XCTFail("A cancelled read ends the merge")
        } catch is CancellationError {}

        XCTAssertEqual(server.readCounts.visibility - readsBefore, 3, "planning, dispatch, and one reconciliation read")
    }

    func testAFailedTrashThatMovedThePhotosRestoresTheDuplicateWhenAnotherDeviceTrashedTheKeptPhoto() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        let keptSource = row("asset-2", names: kept.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        // The other device keeps `duplicate` and trashes `kept`. The trash of this device moves `duplicate`, and its
        // answer fails.
        server.trashAfterDuplicateTrash = kept.nodeID
        server.applyNextTrashThenFail()

        let outcome = try await finder.merge(group, keeping: kept)

        XCTAssertEqual(outcome, .skipped(.keptLeftLibraryDuringMerge))
        XCTAssertEqual(state(of: duplicate), .active, "one copy stays")
        XCTAssertEqual(state(of: kept), .trashed, "the merge of the other device stays")
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, duplicate.nodeID, "the row moves back")
        XCTAssertEqual(store.record(for: keptSource)?.remoteLinkID, duplicate.nodeID, "no row names a trashed photo")
        XCTAssertEqual(violations, [])
    }

    func testAFailedTrashThatMovedEveryDuplicateReportsTheMergeWhileTheKeptPhotoStays() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        server.applyNextTrashThenFail()

        let outcome = try await finder.merge(group, keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(state(of: duplicate), .trashed)
        XCTAssertEqual(state(of: kept), .active)
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, kept.nodeID)
        let stepsBefore = server.steps.count
        _ = try await finder.duplicateGroups()
        XCTAssertEqual(server.steps.count, stepsBefore, "the next scan writes nothing")
        XCTAssertEqual(restores, [])
    }

    func testATrashRefusedForADuplicateThatAnotherDeviceTrashedReportsTheMerge() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        server.rejectsTrashOfTrashedLinks = true
        // Another device merges the same group with the same kept photo and trashes `duplicate` first.
        let server = server!
        let remote = BeforeTrashRemote(base: server) { _ in try? await server.trashDuplicates([duplicate]) }

        let outcome = try await finder(remote: remote).merge(group, keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(state(of: kept), .active)
        XCTAssertEqual(state(of: duplicate), .trashed)
        XCTAssertEqual(restores, [], "nothing comes back")
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, kept.nodeID, "the row names the kept photo")
        let stepsBefore = server.steps.count
        _ = try await finder.duplicateGroups()
        XCTAssertEqual(server.steps.count, stepsBefore, "the merge is no longer pending")
        XCTAssertEqual(violations, [])
    }

    func testDevicesThatMergeTheSameGroupWithTheSameKeptPhotoAtOnceAllReportTheMerge() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicates = [server.seedLink(digest: digest("a")), server.seedLink(digest: digest("a"))]
        indexServer()
        let group = try await onlyGroup()
        server.rejectsTrashOfTrashedLinks = true
        let deviceCount = 4
        // Every device reads the server state and plans before any device trashes.
        let barrier = FinderBarrier(count: deviceCount)
        var finders: [ExactDuplicateFinder] = []
        var rows: [(store: UploadIdentityManifestStore, source: UploadSourceIdentity)] = []
        for number in 0..<deviceCount {
            let folder = directory.appendingPathComponent("device-\(number)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = try XCTUnwrap(
                UploadIdentityManifestStore(
                    url: folder.appendingPathComponent(UploadIdentityManifestStore.databaseFileName)))
            let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: folder))
            let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-\(number)")
            XCTAssertTrue(
                store.upsert(
                    UploadIdentityRecord(
                        source: source, filename: "IMG.JPG", correctedName: "IMG.JPG", fileSize: 10,
                        modificationDate: date(0), sha1Hex: "sha1", nameHash: "nh", contentHash: hash("a"),
                        hashKeyEpoch: epoch, remoteVolumeID: "vol",
                        remoteLinkID: duplicates[number % duplicates.count].nodeID,
                        outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue, updatedAt: date(0))))
            let finder = ExactDuplicateFinder(
                checker: server,
                resolver: UploadDedupePipeline(store: store, checker: server, replacementJournal: journal),
                index: store, identities: store, journal: journal,
                mergeJournal: ExactDuplicateMergeJournalFileStore(accountDataDirectory: folder),
                remote: BeforeTrashRemote(base: server) { _ in await barrier.arrive() }, albums: server)
            finders.append(finder)
            rows.append((store, source))
        }

        let outcomes = await withTaskGroup(of: Result<ExactDuplicateMergeOutcome, any Error>.self) { tasks in
            for finder in finders {
                tasks.addTask {
                    await finder.merge([ExactDuplicateMergeRequest(group: group, kept: kept)])[0]
                }
            }
            var outcomes: [Result<ExactDuplicateMergeOutcome, any Error>] = []
            for await outcome in tasks { outcomes.append(outcome) }
            return outcomes
        }

        XCTAssertEqual(
            outcomes.map { try? $0.get() },
            Array(repeating: .merged(kept: kept, trashed: duplicates, keptDuplicates: [:]), count: deviceCount))
        XCTAssertEqual(server.links.filter { $0.state == .active }.map(\.uid), [kept], "exactly one copy stays")
        XCTAssertEqual(trashCalls.count, deviceCount, "every device sent its trash")
        XCTAssertEqual(restores, [])
        for row in rows {
            XCTAssertEqual(row.store.record(for: row.source)?.remoteLinkID, kept.nodeID)
        }
        XCTAssertEqual(violations, [])
    }

    func testRelatedFileDriftAtFinalVisibilityRefusesBeforeTrash() async throws {
        enum Change: CaseIterable { case hash, beforeRead, lateKeeper, lateSource }
        for change in Change.allCases {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("still"))
            let source = base.seedLink(digest: digest("still"))
            if change == .hash {
                _ = base.seedLink(digest: digest("original file"), main: kept)
                _ = base.seedLink(digest: digest("changed file"), main: kept)
                _ = base.seedLink(digest: digest("original file"), main: source)
            }
            indexServer()
            let newFile = digest("new content")
            let changedHash = hash("changed file")
            let dispatch = DispatchMilestone()
            let changed = CopyEvidenceSwitch()
            let checker = CopyBoundaryChecker(
                base: base,
                beforeSuccessors: { await dispatch.arm() },
                compoundRewrite: { link, copy in
                    if changed.isSet, change == .lateSource || change == .lateKeeper {
                        let parent = change == .lateSource ? source : kept
                        if link == parent.nodeID, copy?.related.isEmpty == true {
                            _ = base.seedLink(digest: newFile, main: parent)
                        }
                        return copy
                    }
                    guard link == source.nodeID, changed.isSet, let copy, let child = copy.related.first else {
                        return copy
                    }
                    let changedChild = UploadRemoteCompound.File(
                        linkID: child.linkID, contentHash: changedHash, nameHash: child.nameHash,
                        mimeType: child.mimeType, tags: child.tags, captureDate: child.captureDate)
                    return UploadRemoteCompound(
                        main: copy.main, related: [changedChild], tags: copy.tags,
                        externalIdentifier: copy.externalIdentifier, captureDate: copy.captureDate,
                        modificationDate: copy.modificationDate)
                },
                beforeVisibility: {
                    guard await dispatch.consume() else { return }
                    if change == .beforeRead { _ = base.seedLink(digest: newFile, main: source) } else { changed.set() }
                })

            _ = try? await finder(checker: checker).merge(try await onlyGroup(), keeping: kept)

            XCTAssertEqual(state(of: source), .active)
            let parent = change == .lateKeeper ? kept : source
            XCTAssertTrue(base.links.contains { $0.mainLinkID == parent.nodeID && $0.state == .active }, "\(change)")
            XCTAssertEqual(mergeJournal.pendingMerges(), [])
            XCTAssertTrue(trashCalls.isEmpty, "\(change)")
        }
    }

    func testLateStoredOrientationReturnsTheTrashedSource() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        indexServer()
        let group = try await onlyGroup()
        let remote = AfterTrashRemote(base: base) {
            base.setStoredDetails([.init(section: "Camera", field: "Orientation", value: Data("[6]".utf8))], of: source)
        }

        _ = try? await finder(remote: remote).merge(group, keeping: kept)

        XCTAssertFalse(trashCalls.isEmpty)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    func testLateVisibleDetailsReturnTheTrashedSource() async throws {
        let changes: [ExactDuplicateFingerprint] = [
            .init(captureTime: Date(timeIntervalSince1970: 123)),
            .init(pixelWidth: 4000, pixelHeight: 3000),
        ]
        for fingerprint in changes {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("still"))
            let source = base.seedLink(digest: digest("still"))
            indexServer()
            let group = try await onlyGroup()
            let remote = AfterTrashRemote(base: base) {
                base.setFingerprint(fingerprint, of: source)
            }

            _ = try? await finder(remote: remote).merge(group, keeping: kept)

            XCTAssertFalse(trashCalls.isEmpty)
            XCTAssertEqual(state(of: source), .active)
            let pending = try XCTUnwrap(mergeJournal.pendingMerges())
            XCTAssertEqual(pending.count, 1)
            XCTAssertNil(pending.first?.waivedDetails, "only a confirmed choice gives up details")
            XCTAssertTrue(mergeJournal.clear(pending))
        }
    }

    func testLateAttachmentStillBlocksEmptyTrashAfterOnlyItsMainReturns() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        indexServer()
        let group = try await onlyGroup()
        let file = digest("late video")
        let remote = AfterTrashRemote(base: base) {
            let child = base.seedLink(digest: file, main: source)
            base.personTrash(child)
            base.refusedRestores = [child.nodeID]
        }
        _ = try? await finder(remote: remote).merge(group, keeping: kept)

        let attachment = try XCTUnwrap(base.links.first { $0.mainLinkID == source.nodeID }?.uid)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(state(of: attachment), .trashed)
        let canEmpty = await finder.confirmNoPendingMerges()
        XCTAssertFalse(canEmpty)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)

        base.refusedRestores = []
        let restoring = await finder.confirmNoPendingMerges()
        XCTAssertFalse(restoring)
        XCTAssertEqual(state(of: attachment), .active)
        let canEmptyAfterRestore = await finder.confirmNoPendingMerges()
        XCTAssertTrue(canEmptyAfterRestore)
    }

    func testFinalVisibilityRecordsANewChildBeforeRefusingToClear() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let plainRead = try await base.compound(ofMainLink: source.nodeID)
        let plain = try XCTUnwrap(plainRead)
        let child = base.seedLink(digest: digest("late child"), main: source)
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        base.personTrash(source)
        base.personTrash(child)
        let beforeFinalRead = CopyEvidenceSwitch()
        let checker = CopyBoundaryChecker(
            base: base,
            trashedCompoundRewrite: { link, copy in link == source.nodeID ? plain : copy },
            visibilityRewrite: { links, answer in
                guard links.contains(source.nodeID) else { return answer }
                defer { beforeFinalRead.set() }
                guard beforeFinalRead.isSet else { return answer }
                // No later read can supply the name if the final check forgets it.
                base.setVisibilityError(URLError(.notConnectedToInternet), whenAskingFor: source.nodeID)
                var answer = answer
                answer[source.nodeID]?.relatedPhotoLinkIDs = [child.nodeID]
                return answer
            })
        var checking = finder(checker: checker)
        checking.keptReadRetryDelay = .zero
        let canEmpty = await checking.confirmNoPendingMerges()
        XCTAssertFalse(canEmpty)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
        XCTAssertEqual(
            mergeJournal.pendingMerges()?.first?.recoveryRequirements?[source.nodeID]?.namedRelatedLinks,
            [child.nodeID])
    }

    func testRecoveryDoesNotForgetAnUnrecordedChildAcrossLaunches() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let read = try await base.compound(ofMainLink: source.nodeID)
        let plain = try XCTUnwrap(read)
        let child = base.seedLink(digest: digest("late child"), main: source)
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        base.personTrash(source)
        base.personTrash(child)
        base.refusedRestores = [child.nodeID]
        let failingJournal = CopyStoppingJournal(base: mergeJournal, onRecord: {}, canWriteEvidence: false)
        let initial = await finder(mergeJournal: failingJournal).confirmNoPendingMerges()
        XCTAssertFalse(initial)
        XCTAssertEqual(state(of: child), .trashed)
        let relaunched = finder(
            checker: CopyBoundaryChecker(
                base: base, compoundRewrite: { link, copy in link == source.nodeID ? plain : copy }))
        let canEmpty = await relaunched.confirmNoPendingMerges()
        XCTAssertFalse(canEmpty)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    func testAHealthyRetryClearsAnInterruptedRecoveryCheckpoint() async throws {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        indexServer()
        var checkpoint = plainRecoveryIntent(kept: kept, source: source)
        checkpoint.recoveryRequirements = [:]
        checkpoint.recoveryReadPending = true
        checkpoint.recoveryRequiresOriginals = true
        XCTAssertTrue(mergeJournal.record([checkpoint]))
        let trash = CountingTrash()
        let unreadableKeeper = CopyBoundaryChecker(
            base: server, compoundRewrite: { link, copy in link == kept.nodeID ? nil : copy })
        await assertKeepsTheTrash(
            try await RecentlyDeletedEmptying.empty(
                trash, checkingMergesWith: finder(checker: unreadableKeeper), accountDataDirectory: directory))
        XCTAssertEqual(trash.emptied, 0)

        try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)

        XCTAssertEqual(trash.emptied, 1)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testAHandledDisconnectAfterSharedTrashLeavesNoInterruptedReadOnRestart() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        server.relatedLookupFailsForTrashedMain = true
        server.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts
        server.visibilityErrorAfterDuplicateTrash = URLError(.notConnectedToInternet)
        var engine = finder
        engine.keptReadRetryDelay = .zero

        let results = await engine.merge(requestsFor([(groups[0], first.0), (groups[1], second.0)]), in: run)

        XCTAssertTrue(results.endsWithLostConnection)
        let intents = try XCTUnwrap(mergeJournal.pendingMerges())
        XCTAssertEqual(intents.count, 2)
        XCTAssertTrue(intents.allSatisfy { $0.recoveryReadPending != true })
        server.failNextVisibilityReads(0)
        let settled = await finder.confirmNoPendingMerges()
        XCTAssertTrue(settled)
        XCTAssertEqual([first.1, second.1].map(state), [.trashed, .trashed])
        XCTAssertEqual(trashCalls.count, 1)
    }

    func testATrashWithMatchingLivePhotoVideosSharesTheRequestAndKeepsBothTwins() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        let kept = [first.0, second.0].map { server.seedLink(digest: digest("video"), main: $0) }
        let sources = [first.1, second.1].map { server.seedLink(digest: digest("video"), main: $0) }

        let results = await finder.merge(requestsFor([(groups[0], first.0), (groups[1], second.0)]), in: run)

        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(kept.map(state), [.active, .active])
        // The server moves mains. The videos stay linked to their original main.
        XCTAssertEqual([first.1, second.1].map(state), [.trashed, .trashed])
        for (file, main) in zip(sources, [first.1, second.1]) {
            XCTAssertEqual(server.links.first { $0.linkID == file.nodeID }?.mainLinkID, main.nodeID)
        }
        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        XCTAssertEqual(violations, [])
    }

    func testAnInterruptedRecoveryWaitsForCorroborationOfTheRelatedNames() async throws {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        indexServer()
        var checkpoint = plainRecoveryIntent(kept: kept, source: source)
        checkpoint.recoveryRequirements = [:]
        checkpoint.recoveryReadPending = true
        XCTAssertTrue(mergeJournal.record([checkpoint]))
        server.personTrash(source)
        server.relatedLookupFailsForTrashedMain = true

        let beforeRecovery = await finder.confirmNoPendingMerges()

        XCTAssertFalse(beforeRecovery)
        XCTAssertEqual(state(of: source), .active, "the incomplete read still permits a safe restore")
        let afterRecovery = await finder.confirmNoPendingMerges()
        XCTAssertTrue(afterRecovery)
    }

    func testAnInterruptedRecoveryRequiresAnEvidenceWriteEvenWhenTheEvidenceMatches() async throws {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        let failedClear = CopyStoppingJournal(base: mergeJournal, onRecord: {}, canClear: false)
        let first = await finder(mergeJournal: failedClear).confirmNoPendingMerges()
        XCTAssertFalse(first)
        let checkpoint = try XCTUnwrap(mergeJournal.pendingMerges()?.first)
        XCTAssertEqual(checkpoint.recoveryReadPending, true)
        XCTAssertEqual(Set(checkpoint.recoveryRequirements?.keys.sorted() ?? []), [kept.nodeID, source.nodeID])

        let writes = CopyEvidenceSwitch()
        let files = StorageFaultFiles()
        files.watch(
            failing: [1],
            onStart: { operation in
                if operation == "replace exact-duplicate-merge-evidence-v1.json" { writes.set() }
            })
        let diskFull = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory, fileSystem: files)
        let trash = CountingTrash()
        await assertKeepsTheTrash(
            try await RecentlyDeletedEmptying.empty(
                trash, checkingMergesWith: finder(mergeJournal: diskFull), accountDataDirectory: directory))

        XCTAssertTrue(writes.isSet, "A retry must attempt a durable write even when the evidence matches")
        XCTAssertEqual(trash.emptied, 0)
        XCTAssertEqual(mergeJournal.pendingMerges(), [checkpoint])

        server.personTrash(source)
        server.personEmptyTrash()
        try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)
        XCTAssertEqual(trash.emptied, 1)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])

        // Now only the source survives. It can leave the library during the last node read.
        let base = try XCTUnwrap(server)
        let lost = base.seedLink(digest: digest("still"))
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: lost, source: kept)]))
        let interrupted = await finder(mergeJournal: failedClear).confirmNoPendingMerges()
        XCTAssertFalse(interrupted)
        base.personTrash(lost)
        base.personEmptyTrash()
        let read = CopyEvidenceSwitch()
        let remote = LastHolderFactsRemote(base: base, holder: kept) {
            if read.isSet { base.personTrash(kept) }
            read.set()
        }
        let allowed = await finder(remote: remote).confirmNoPendingMerges()
        XCTAssertFalse(allowed)
        XCTAssertEqual(state(of: kept), .active)
        let verified = await finder.confirmNoPendingMerges()
        XCTAssertTrue(verified)
    }

    func testTheRankedCopyPreservesTheFavoriteAndClearsRecovery() async throws {
        for keeperStartsFavorite in [true, false] {
            let seed = "favorite-\(keeperStartsFavorite)"
            let kept = server.seedLink(digest: digest(seed))
            let source = server.seedLink(digest: digest(seed))
            try await server.markFavorite([keeperStartsFavorite ? kept : source])
            server.fileIntoOwnAlbum(kept)
            indexServer()
            let groups = try await finder.duplicateGroups().groups
            let group = try XCTUnwrap(groups.first { $0.members.contains(kept) })

            let outcome = try await finder.merge(group, keeping: kept)

            XCTAssertEqual(outcome, .merged(kept: kept, trashed: [source], keptDuplicates: [:]))
            XCTAssertEqual(server.links.first { $0.linkID == kept.nodeID }?.favorite, true)
            XCTAssertEqual(state(of: source), .trashed)
            XCTAssertEqual(mergeJournal.pendingMerges(), [])
        }
    }

    func testRecoveryStillBlocksAfterBothEvidenceWritesFailAndAnotherDeviceRestoresTheMain() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let read = try await base.compound(ofMainLink: source.nodeID)
        let plain = try XCTUnwrap(read)
        let child = base.seedLink(digest: digest("late child"), main: source)
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        base.personTrash(source)
        base.personTrash(child)
        let diskFull = CopyStoppingJournal(
            base: mergeJournal, onRecord: {}, canWriteEvidence: false, canWriteNewChildIDs: false)
        let initial = await finder(mergeJournal: diskFull).confirmNoPendingMerges()
        XCTAssertFalse(initial)
        XCTAssertEqual(state(of: source), .trashed)
        base.personRestore(source)

        let checker = CopyBoundaryChecker(
            base: base, compoundRewrite: { link, copy in link == source.nodeID ? plain : copy })
        let reopenedJournal = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
        let afterLaunch = await finder(checker: checker, mergeJournal: reopenedJournal).confirmNoPendingMerges()

        XCTAssertFalse(afterLaunch)
        XCTAssertEqual(state(of: child), .active, "the retry restored the child identified by the separate name read")
        let pending = try XCTUnwrap(reopenedJournal.pendingMerges()?.first)
        XCTAssertEqual(pending.recoveryRequirements?[source.nodeID]?.namedRelatedLinks, [child.nodeID])
    }

    func testJointTrashDuringAnAttachmentReadCannotGiveUpTheKeepersCamera() async throws {
        for initiallyLater in [true, false] {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("still"))
            let source = base.seedLink(digest: digest("still"))
            let other = base.seedLink(digest: digest("still"))
            let child = base.seedLink(digest: digest("video"), main: other)
            base.setStoredDetails([StoredDetail(section: "Camera", field: "Model", value: Data("[6]".utf8))], of: kept)
            let intent = pendingIntent(
                kept: kept, duplicate: source, and: other, seed: "still", trashedAt: base.serverTime)
            XCTAssertTrue(mergeJournal.record([intent]))
            base.personTrash(source)
            base.personTrash(other)
            if initiallyLater { base.serverTime += 7200 }
            base.personTrash(kept)
            let changed = CopyEvidenceSwitch()
            let checker = CopyBoundaryChecker(
                base: base,
                visibilityRead: { ids in
                    guard ids.contains(child.nodeID), !changed.isSet,
                        base.links.contains(where: { $0.linkID == other.nodeID && $0.state == .active })
                    else { return }
                    changed.set()
                    base.serverTime += 7200
                    base.personTrash(source)
                    base.afterNextVisibilityRead {
                        if !initiallyLater { base.personRestore(source) }
                        base.personRestore(kept)
                        base.serverTime += 60
                        base.personTrash(kept)
                    }
                })
            await finder(checker: checker).resolvePendingMerges()
            XCTAssertTrue(changed.isSet)
            let pending = try XCTUnwrap(mergeJournal.pendingMerges())
            XCTAssertTrue(state(of: kept) == .active || !pending.isEmpty, "initially later: \(initiallyLater)")
            XCTAssertTrue(mergeJournal.clear(pending))
        }
    }

    func testLegacyKeeperGoneNeedsEveryOriginal() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let source = server.seedLink(digest: digest("a"))
        let other = server.seedLink(digest: digest("a"))
        var intent = pendingIntent(kept: kept, duplicate: source, and: other, seed: "a", trashedAt: server.serverTime)
        intent.recoveryRequirements = [kept.nodeID: .init(files: [.init(link: kept.nodeID, hash: hash("a"))])]
        server.personTrash(kept)
        server.personEmptyTrash()
        server.personTrash(other)
        XCTAssertTrue(mergeJournal.record([intent]))
        let partial = await finder.confirmNoPendingMerges()
        XCTAssertFalse(partial)
        XCTAssertEqual(state(of: other), .active)
        let complete = await finder.confirmNoPendingMerges()
        XCTAssertTrue(complete)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 0)

        intent.recoveryReadPending = true
        XCTAssertTrue(mergeJournal.record([intent]))
        let interrupted = await finder.confirmNoPendingMerges()
        XCTAssertTrue(interrupted)
        intent.recoveryRequirements?[kept.nodeID]?.namedRelatedLinks = ["missing"]
        XCTAssertTrue(mergeJournal.record([intent]))
        let missingChild = await finder.confirmNoPendingMerges()
        XCTAssertFalse(missingChild)

        intent = try XCTUnwrap(mergeJournal.pendingMerges()?.first)
        XCTAssertTrue(mergeJournal.clear([intent]))
        intent.recoveryReadPending = nil
        intent.recoveryRequirements?[kept.nodeID]?.namedRelatedLinks = []
        intent.recoveryRequirements?[kept.nodeID]?.singleValues = [Data(repeating: 1, count: 32)]
        intent.recoveryRequirements?[kept.nodeID]?.albums = [.init(volumeID: kept.volumeID, albumID: "only-here")]
        XCTAssertTrue(mergeJournal.record([intent]))
        let originals = await finder.confirmNoPendingMerges()
        XCTAssertTrue(originals, "the permanently deleted keeper alone held those details")

        // Neither original alone holds the video and the tag.
        server.setTags([9999], of: other)
        intent.recoveryRequirements?[other.nodeID]?.tags = [9999]
        intent.recoveryRequirements?[kept.nodeID]?.files.insert(.init(link: "video", hash: hash("video")))
        intent.recoveryRequirements?[kept.nodeID]?.namedRelatedLinks = ["video"]
        intent.recoveryRequirements?[kept.nodeID]?.relatedDetails = ["video": [Data(repeating: 2, count: 32)]]
        XCTAssertTrue(mergeJournal.record([intent]))
        let missing = await finder.confirmNoPendingMerges()
        XCTAssertFalse(missing)
        _ = server.seedLink(digest: digest("video"), main: source)
        let twin = await finder.confirmNoPendingMerges()
        XCTAssertTrue(twin, "only the permanently deleted video had those details")

        // The last original still carries the other source, but never had the keeper's album.
        server.setTags([9999], of: source)
        server.personTrash(other)
        server.personEmptyTrash()
        XCTAssertTrue(mergeJournal.record([intent]))
        let holder = await finder.confirmNoPendingMerges()
        XCTAssertTrue(holder)
    }

    func testConcurrentSourceRestoreCannotUndoALaterKeeperDeletion() async {
        let base = EditScenarioServer()
        server = base
        let kept = base.seedLink(digest: digest("a"))
        let source = base.seedLink(digest: digest("a"))
        let intent = pendingIntent(kept: kept, duplicate: source, seed: "a", trashedAt: base.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))
        base.personTrash(source)
        base.serverTime += 7200
        base.personTrash(kept)
        base.makeDetailsUnreadable(of: kept)
        base.afterNextVisibilityRead { base.personRestore(source) }
        await finder.resolvePendingMerges()
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(state(of: kept), .trashed)
    }

    func testRestoringTheKeeperAndSourcesFitsOneRequest() async {
        let kept = server.seedLink(digest: digest("a"))
        let limit = ExactDuplicateFinder.maximumTrashRequestSize
        let sources = (0..<limit).map { _ in server.seedLink(digest: digest("a")) }
        server.setStoredDetails([StoredDetail(section: "Camera", field: "Model", value: Data("[6]".utf8))], of: kept)
        let intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("a"), hashKeyEpoch: epoch,
            members: sources.map {
                .init(link: $0.nodeID, moves: [.init(from: $0.nodeID, to: kept.nodeID, contentHash: hash("a"))])
            }, trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))
        for uid in sources + [kept] { server.personTrash(uid) }
        server.refusedRestores = Set(sources.dropFirst().map(\.nodeID) + [kept.nodeID])
        await finder.resolvePendingMerges()
        XCTAssertEqual(state(of: sources[0]), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)

        server.refusedRestores = []
        server.personTrash(sources[0])
        await finder.resolvePendingMerges()
        XCTAssertEqual(sources.filter { state(of: $0) == .active }.count, limit)
        XCTAssertEqual(state(of: kept), .trashed)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
        await finder.resolvePendingMerges()
        XCTAssertEqual(state(of: kept), .active)
        let complete = await finder.confirmNoPendingMerges()
        XCTAssertTrue(complete)
    }

    func testAnOversizedMergeRestoresThenForgetsOnlyItsOwnBindings() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let count = UploadDedupePipeline.protonDuplicateBatchSize
        let sources = base.seedLinks(digests: Array(repeating: digest("still"), count: count + 1))
        let first = sources[0]
        let read = try await base.compound(ofMainLink: first.nodeID)
        let plain = try XCTUnwrap(read)
        let child = base.seedLink(digest: digest("video"), main: first)
        let owner = row("keeper", names: kept.nodeID, contentHash: hash("still"))
        let video = row("movie", names: child.nodeID, contentHash: hash("video"))
        let other = row("other", names: "unrelated", contentHash: hash("still"))
        let foreign = row("foreign", names: kept.nodeID, contentHash: hash("still"))
        var foreignRow = try XCTUnwrap(store.record(for: foreign))
        foreignRow.remoteVolumeID = "elsewhere"
        XCTAssertTrue(store.upsert(foreignRow))
        let content = hash("still")
        var intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: content, hashKeyEpoch: epoch,
            members: sources.map {
                .init(link: $0.nodeID, moves: [.init(from: $0.nodeID, to: kept.nodeID, contentHash: content)])
            }, trashedAt: nil)
        intent.recoveryRequirements = [:]
        intent.recoveryReadPending = true
        XCTAssertTrue(mergeJournal.record([intent]))
        for link in sources + [kept, child] { base.personTrash(link) }
        base.refusedRestores = [child.nodeID]
        let hidden = CopyBoundaryChecker(
            base: base, compoundRewrite: { link, copy in link == first.nodeID ? plain : copy },
            trashedCompoundRewrite: { link, copy in link == first.nodeID ? plain : copy })
        for _ in 0..<4 { await finder(checker: hidden).resolvePendingMerges() }
        XCTAssertTrue((sources + [kept]).allSatisfy { state(of: $0) == .active })
        XCTAssertEqual(
            mergeJournal.pendingMerges()?.first?.recoveryRequirements?[first.nodeID]?.namedRelatedLinks,
            [child.nodeID])
        base.refusedRestores = []
        let identities = CountingIdentityStore(base: store)
        identities.ownersUnknown = true
        await finder(identities: identities).resolvePendingMerges()
        XCTAssertEqual(state(of: child), .active)
        let unknown = await finder(identities: identities).confirmNoPendingMerges()
        XCTAssertFalse(unknown)
        XCTAssertEqual(store.record(for: owner)?.remoteLinkID, kept.nodeID)
        let proved = try XCTUnwrap(mergeJournal.pendingMerges()?.first)
        var incomplete = finder(checker: CopyBoundaryChecker(base: base, malformedVisibilityFor: sources[1].nodeID))
        incomplete.keptReadRetryDelay = .zero
        let missing = await incomplete.confirmNoPendingMerges()
        XCTAssertFalse(missing)
        XCTAssertEqual(store.record(for: video)?.remoteLinkID, child.nodeID)
        let manifest = try XCTUnwrap(store)
        let late = row("late", names: sources[1].nodeID, contentHash: content)
        let binding = try XCTUnwrap(manifest.record(for: late))
        XCTAssertTrue(manifest.forgetRemoteLinks([sources[1].nodeID], of: late))
        identities.ownersUnknown = false
        identities.afterOwnerSnapshot = { _ = manifest.upsert(binding) }
        let raced = await finder(identities: identities).confirmNoPendingMerges()
        XCTAssertFalse(raced)
        XCTAssertEqual(manifest.record(for: late)?.remoteLinkID, sources[1].nodeID)
        let offline = CopyBoundaryChecker(base: base, epoch: { throw URLError(.notConnectedToInternet) })
        let uncertain = await finder(checker: offline).confirmNoPendingMerges()
        XCTAssertFalse(uncertain)
        XCTAssertEqual(manifest.record(for: late)?.remoteLinkID, sources[1].nodeID)
        let rotated = CopyBoundaryChecker(base: base, epoch: { "rotated" })
        let confirmed = await finder(checker: rotated).confirmNoPendingMerges()
        XCTAssertTrue(confirmed)
        for source in [owner, video, late] { XCTAssertNil(store.record(for: source)?.remoteLinkID) }
        XCTAssertEqual(store.record(for: other)?.remoteLinkID, "unrelated")
        XCTAssertEqual(store.record(for: foreign), foreignRow)

        // Each copy with every recorded file and detail can settle the job after an original is permanently gone.
        _ = base.seedLink(digest: digest("video"), main: sources[3])
        for gone in [sources[2], kept] {
            XCTAssertTrue(mergeJournal.record([proved]))
            base.personTrash(gone)
            base.personEmptyTrash()
            let resolved = await finder.confirmNoPendingMerges()
            XCTAssertTrue(resolved, gone.nodeID)
        }
        XCTAssertTrue(trashCalls.isEmpty)
        XCTAssertLessThanOrEqual(base.largestVisibilityRead, count)
    }

    func testASecondDeletionWhileRestoringTheSourceStands() async throws {
        for video in [true, false] {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("still"))
            let source = base.seedLink(digest: digest("still"))
            if video {
                _ = base.seedLink(digest: digest("only video"), main: kept)
            } else {
                base.setStoredDetails(
                    [StoredDetail(section: "Camera", field: "Model", value: Data("[6]".utf8))], of: kept)
            }
            let intent = pendingIntent(kept: kept, duplicate: source, seed: "still", trashedAt: base.serverTime)
            XCTAssertTrue(mergeJournal.record([intent]))
            base.personTrash(source)
            base.personTrash(kept)
            let changed = CopyEvidenceSwitch()
            let checker = CopyBoundaryChecker(
                base: base,
                visibilityRead: { _ in
                    guard !changed.isSet,
                        base.links.contains(where: { $0.linkID == source.nodeID && $0.state == .active })
                    else { return }
                    changed.set()
                    base.personRestore(kept)
                    base.serverTime += 7200
                    base.personTrash(kept)
                })
            await finder(checker: checker).resolvePendingMerges()
            XCTAssertTrue(changed.isSet)
            XCTAssertEqual(state(of: source), .active)
            XCTAssertEqual(state(of: kept), .trashed, "video: \(video)")
            let pending = try XCTUnwrap(mergeJournal.pendingMerges())
            XCTAssertTrue(mergeJournal.clear(pending))
        }
    }

    func testRecoveryRestoresTheKeepersUniqueDetailsOrChildWhenAPlainSourceReturns() async throws {
        for video in [true, false] {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("still"))
            let source = base.seedLink(digest: digest("still"))
            let child = video ? base.seedLink(digest: digest("only video"), main: kept) : nil
            let camera = StoredDetail(section: "Camera", field: "Model", value: Data("[6]".utf8))
            if !video { base.setStoredDetails([camera], of: kept) }
            indexServer()
            let group = try await onlyGroup()
            let remote = AfterTrashRemote(base: base) {
                base.personTrash(kept)
                if let child { base.personTrash(child) }
            }
            _ = try? await finder(remote: remote).merge(group, keeping: kept)

            XCTAssertFalse(trashCalls.isEmpty)
            XCTAssertEqual(state(of: source), .active)
            XCTAssertEqual(state(of: kept), .active)
            if let child { XCTAssertEqual(state(of: child), .active) }
            let canEmpty = await finder.confirmNoPendingMerges()
            XCTAssertTrue(canEmpty)

            guard !video else { continue }
            // An older dispatch recorded the keeper's files without the camera details.
            var legacy = plainRecoveryIntent(kept: kept, source: source)
            legacy.recoveryRequirements = [kept.nodeID: .init(files: [.init(link: kept.nodeID, hash: hash("still"))])]
            XCTAssertTrue(mergeJournal.record([legacy]))
            base.personTrash(kept)
            let unreadable = CopyBoundaryChecker(base: base, trashedCompoundRewrite: { _, _ in nil })
            let accepted = await finder(checker: unreadable).confirmNoPendingMerges()
            XCTAssertFalse(accepted)
            XCTAssertEqual(state(of: kept), .active)
            let verified = await finder.confirmNoPendingMerges()
            XCTAssertTrue(verified)

            // Both are active until the last file read loses the only original with the camera details.
            XCTAssertTrue(mergeJournal.record([legacy]))
            let read = CopyEvidenceSwitch()
            let disappearing = CopyBoundaryChecker(
                base: base,
                compoundRewrite: { link, copy in
                    guard link == kept.nodeID else { return copy }
                    if read.isSet {
                        base.personTrash(kept)
                        return nil
                    }
                    read.set()
                    return copy
                })
            let allowed = await finder(checker: disappearing).confirmNoPendingMerges()
            XCTAssertFalse(allowed)
            XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
            let saved = try XCTUnwrap(mergeJournal.pendingMerges()?.first)
            await finder.resolvePendingMerges()
            XCTAssertEqual(state(of: kept), .active, "a trashed keeper still has its own camera details")
            let afterRestore = await finder.confirmNoPendingMerges()
            XCTAssertTrue(afterRestore)

            // The source now covers the saved details, but a new video on the keeper is unreadable.
            XCTAssertTrue(mergeJournal.record([saved]))
            base.setStoredDetails([camera], of: source)
            let added = base.seedLink(digest: digest("late video"), main: kept)
            base.personTrash(kept)
            base.relatedLookupFailsForTrashedMain = true
            let canDiscard = await finder(checker: unreadable).confirmNoPendingMerges()
            XCTAssertFalse(canDiscard)
            XCTAssertEqual(state(of: kept), .active)
            let rechecked = await finder.confirmNoPendingMerges()
            XCTAssertTrue(rechecked)
            XCTAssertEqual(state(of: added), .active)
        }
    }

    func testAContradictorySharedMemberRefusesEveryOtherSource() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let shared = base.seedLink(digest: digest("still"))
        base.share(shared)
        indexServer()
        let group = try await onlyGroup()
        let remote = SharedMemberFactsRemote(base: base, member: shared)
        _ = try? await finder(remote: remote).merge(group, keeping: kept)

        XCTAssertEqual(state(of: source), .active)
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testOriginalIDsAndHashesCanProveAChildWithoutRawTags() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let child = base.seedLink(digest: digest("video"), main: source)
        indexServer()
        let intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
            members: [
                .init(
                    link: source.nodeID,
                    moves: [
                        .init(from: child.nodeID, to: "old-twin", contentHash: hash("video"))
                    ])
            ], trashedAt: nil)
        XCTAssertTrue(mergeJournal.record([intent]))
        let checker = CopyBoundaryChecker(
            base: base,
            compoundRewrite: { link, copy in
                guard link == source.nodeID, let copy else { return copy }
                return UploadRemoteCompound(
                    main: copy.main,
                    related: copy.related.map {
                        .init(
                            linkID: $0.linkID, contentHash: $0.contentHash, nameHash: $0.nameHash, mimeType: $0.mimeType
                        )
                    }, tags: copy.tags, externalIdentifier: copy.externalIdentifier, captureDate: copy.captureDate,
                    modificationDate: copy.modificationDate)
            })
        let canEmpty = await finder(checker: checker).confirmNoPendingMerges()
        XCTAssertTrue(canEmpty)
    }

    func testMalformedCompressedVisibilityDoesNotBlockAnotherIntent() async throws {
        let base = try XCTUnwrap(server)
        let first = base.seedLink(digest: digest("first"))
        let firstSource = base.seedLink(digest: digest("first"))
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        indexServer()
        XCTAssertTrue(
            mergeJournal.record([
                pendingIntent(kept: first, duplicate: firstSource, seed: "first", trashedAt: 100),
                plainRecoveryIntent(kept: kept, source: source),
            ]))
        base.personTrash(firstSource)
        base.personTrash(kept)
        base.personTrash(source)
        base.setVisibilityError(URLError(.cannotDecodeContentData), whenAskingFor: first.nodeID)
        var checking = finder()
        checking.keptReadRetryDelay = .zero
        _ = await checking.confirmNoPendingMerges()

        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.kept), [first.nodeID])
    }

    func testTheUploadOfAMissingChildCarriesItsCategories() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let remote = CopyingDuplicateRemote(base: base)
        copyRemotes.append((remote, 1, 1))
        let child = try remote.seed(Data("video bytes".utf8), under: source, in: directory)
        base.setTags([PhotoTag.screenshots.rawValue], of: child)
        server.setStoredDetails([orientation], of: kept)
        indexServer()

        _ = try? await finder(remote: remote).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(remote.requests.map(\.tags), [[PhotoTag.screenshots.rawValue]])
        XCTAssertEqual(state(of: source), .trashed)
    }

    func testEqualBytesAndDifferentChildTagsPairWithTheMatchingTwin() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let keptX = base.seedLink(digest: digest("frame"), main: kept)
        let keptY = base.seedLink(digest: digest("frame"), main: kept)
        let sourceY = base.seedLink(digest: digest("frame"), main: source)
        let sourceX = base.seedLink(digest: digest("frame"), main: source)
        for frame in [keptX, sourceX] { base.setTags([PhotoTag.screenshots.rawValue], of: frame) }
        for frame in [keptY, sourceY] { base.setTags([PhotoTag.videos.rawValue], of: frame) }
        indexServer()

        _ = try? await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(state(of: source), .trashed)
        XCTAssertEqual(state(of: kept), .active)
    }

    func testOldMergeWithoutAKeeperNeedsTwoFullReadsOfEveryOriginal() async throws {
        enum Change: CaseIterable {
            case none, interrupted, reduced, waiver, keeperProof, child, oldChild, unreadable, lateTrash, keeperReturns
            case firstEpoch, finalEpoch, firstDetails, lastDetails, noMove, unknownRole, unrelatedProof, secondKeeper
        }
        for change in Change.allCases {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("still"))
            let source = base.seedLink(digest: digest("still"))
            let owner = row("local", names: kept.nodeID, contentHash: hash("still"))
            var intent = plainRecoveryIntent(kept: kept, source: source)
            base.personTrash(kept)
            base.personEmptyTrash()
            intent.recoveryRequirements = [:]
            switch change {
            case .interrupted: intent.recoveryReadPending = true
            case .reduced: intent.recoveryRequiresOriginals = true
            case .waiver: intent.waivedDetails = [Data([1])]
            case .keeperProof: intent.recoveryRequirements?[kept.nodeID] = .init()
            case .unrelatedProof: intent.recoveryRequirements?["different"] = .init()
            case .noMove:
                intent = ExactDuplicateMergeIntent(
                    volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
                    members: [.init(link: source.nodeID, moves: [])], trashedAt: nil)
            case .child: _ = base.seedLink(digest: digest("child"), main: source)
            case .oldChild: intent.recoveryRequirements?[source.nodeID] = .init(relatedDetails: ["child": []])
            case .firstEpoch:
                intent.recoveryRequirements?[source.nodeID] = .init(
                    files: [.init(link: source.nodeID, hash: hash("still"))])
            default: intent.recoveryRequirements = nil
            }
            XCTAssertTrue(mergeJournal.record([intent]))
            let epochs = VisibilityReadLog()
            let visibility = VisibilityReadLog()
            let checker = CopyBoundaryChecker(
                base: base,
                epoch: { [epoch] in
                    epochs.record([])
                    let index = epochs.calls.count
                    return change == .firstEpoch && index == 1 || change == .finalEpoch && index == 3 ? "new" : epoch
                },
                visibilityRead: { ids in
                    visibility.record(ids)
                    if change == .lateTrash && visibility.calls.count == 3 { base.personTrash(source) }
                    if change == .firstDetails || change == .lastDetails {
                        let fails = visibility.calls.count == (change == .firstDetails ? 1 : 2)
                        base.setFingerprint(
                            .init(captureTime: fails ? Date(timeIntervalSince1970: 1) : nil), of: source)
                    }
                },
                visibilityRewrite: { _, answer in
                    var answer = answer
                    if change == .unknownRole {
                        answer[source.nodeID] = .init(isActive: true, mainPhotoLinkID: nil)
                    }
                    if change == .keeperReturns && visibility.calls.count == 3
                        || change == .secondKeeper && visibility.calls.count == 2
                    {
                        answer[kept.nodeID] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
                    }
                    return answer
                }, answersIncompletely: change == .unreadable)
            var recovery = finder(checker: checker)
            recovery.keptReadRetryDelay = .zero
            let clear = await recovery.confirmNoPendingMerges()
            let safe = change == .none || change == .interrupted
            XCTAssertEqual(clear, safe, "\(change)")
            XCTAssertEqual(store.record(for: owner)?.remoteLinkID, safe ? source.nodeID : kept.nodeID, "\(change)")
            let pending = try XCTUnwrap(mergeJournal.pendingMerges())
            XCTAssertEqual(pending.count, safe ? 0 : 1, "\(change)")
            XCTAssertTrue(mergeJournal.clear(pending))
            XCTAssertTrue(trashCalls.isEmpty)
        }
    }

    func testEveryAttachmentPageIncludesItsKeeper() async throws {
        let limit = UploadDedupePipeline.protonDuplicateBatchSize
        for (count, change) in [(limit - 1, false), (limit, false), (limit, true)] {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("still"))
            let source = base.seedLink(digest: digest("still"))
            let children = Set((0..<count).map { base.seedLink(digest: digest("file-\($0)"), main: kept).nodeID })
            let intent = ExactDuplicateMergeIntent(
                volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
                members: [
                    .init(
                        link: source.nodeID,
                        moves: [.init(from: source.nodeID, to: kept.nodeID, contentHash: hash("still"))])
                ], trashedAt: nil)
            XCTAssertTrue(mergeJournal.record([intent]))
            base.personTrash(source)
            let pages = VisibilityReadLog()
            let checker = CopyBoundaryChecker(
                base: base,
                visibilityRead: { ids in
                    guard !children.isDisjoint(with: ids) else { return }
                    pages.record(ids)
                    if change && pages.calls.count == 2 { base.personTrash(kept) }
                },
                visibilityRewrite: { _, answer in
                    var result = answer
                    result[kept.nodeID]?.relatedPhotoLinkIDs = children
                    return result
                })
            let clear = await finder(checker: checker).confirmNoPendingMerges()
            XCTAssertEqual(pages.calls.prefix(2).map(\.count), count < limit ? [limit] : [limit, 2])
            XCTAssertTrue(pages.calls.allSatisfy { $0.contains(kept.nodeID) })
            if change {
                XCTAssertFalse(clear)
                XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
            } else {
                XCTAssertTrue(clear)
                XCTAssertEqual(state(of: source), .trashed)
            }
        }
    }

    func testRecoveryRechecksTheKeepersVideoAfterReadingTheSource() async throws {
        enum Change: CaseIterable { case removedVideo, trashedKeeper, addedSourceVideo, emptyList, wrongParent }
        for change in Change.allCases {
            server = EditScenarioServer()
            let base = try XCTUnwrap(server)
            let kept = base.seedLink(digest: digest("still"))
            let source = base.seedLink(digest: digest("still"))
            let keptVideo = base.seedLink(digest: digest("video"), main: kept)
            let sourceVideo = base.seedLink(digest: digest("video"), main: source)
            indexServer()
            let intent = ExactDuplicateMergeIntent(
                volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
                members: [
                    .init(
                        link: source.nodeID,
                        moves: [
                            .init(from: source.nodeID, to: kept.nodeID, contentHash: hash("still")),
                            .init(from: sourceVideo.nodeID, to: keptVideo.nodeID, contentHash: hash("video")),
                        ])
                ], trashedAt: nil)
            XCTAssertTrue(mergeJournal.record([intent]))
            base.personTrash(source)
            let checker = CopyBoundaryChecker(
                base: base,
                trashedCompoundRewrite: { link, copy in
                    guard link == source.nodeID else { return copy }
                    if change == .removedVideo { base.personTrash(keptVideo) }
                    if change == .addedSourceVideo {
                        _ = base.seedLink(digest: Data(repeating: 7, count: 20), main: source)
                    }
                    return copy
                })
            let remote = LastHolderFactsRemote(base: base, holder: kept, others: [keptVideo]) {
                if change == .trashedKeeper { base.personTrash(kept) }
                if change == .wrongParent {
                    base.setVisibility(
                        .init(isActive: true, mainPhotoLinkID: source.nodeID, hasExplicitState: true),
                        for: keptVideo.nodeID)
                }
                if change == .emptyList {
                    base.setVisibility(
                        .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, relatedPhotoLinkIDs: []),
                        for: kept.nodeID)
                }
            }

            let canEmpty = await finder(remote: remote, checker: checker).confirmNoPendingMerges()

            XCTAssertFalse(canEmpty, "\(change)")
            XCTAssertEqual(state(of: source), .active, "\(change)")
            let pending = try XCTUnwrap(mergeJournal.pendingMerges())
            XCTAssertEqual(pending.count, 1, "\(change)")
            XCTAssertTrue(mergeJournal.clear(pending))
        }
    }

    func testRecoveryCannotClearAfterTheEpochChangesDuringTheLastHolderRead() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        base.personTrash(source)
        let changed = CopyEvidenceSwitch()
        let checker = CopyBoundaryChecker(base: base, epoch: { changed.isSet ? "new-epoch" : "scenario-epoch" })
        let remote = LastHolderFactsRemote(base: base, holder: kept) { changed.set() }

        let canEmpty = await finder(remote: remote, checker: checker).confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    func testRecoveryRejectsAKeeperCategoryRemovedBeforeItsLastNodeRead() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        base.setTags([PhotoTag.screenshots.rawValue], of: kept)
        base.setTags([PhotoTag.screenshots.rawValue], of: source)
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        base.personTrash(source)
        let remote = LastHolderFactsRemote(base: base, holder: kept) { base.setTags([], of: kept) }

        let canEmpty = await finder(remote: remote).confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    func testRecoveryCannotClearWhenTheTrashedChildHasUniqueOrientation() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let keptVideo = base.seedLink(digest: digest("video"), main: kept)
        let sourceVideo = base.seedLink(digest: digest("video"), main: source)
        indexServer()
        let remote = AfterTrashRemote(base: base) {
            base.setStoredDetails(
                [.init(section: "Camera", field: "Orientation", value: Data("[6]".utf8))], of: sourceVideo)
            base.personTrash(sourceVideo)
            base.refusedRestores = [sourceVideo.nodeID]
        }

        _ = try? await finder(remote: remote).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual(state(of: keptVideo), .active)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(state(of: sourceVideo), .trashed)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
        let canEmpty = await finder.confirmNoPendingMerges()
        XCTAssertFalse(canEmpty)
    }

    func testAChildCategoryWithoutAnEquivalentTwinRefusesTrash() async throws {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        _ = server.seedLink(digest: digest("child"), main: kept)
        let child = server.seedLink(digest: digest("child"), main: source)
        server.setTags([9999], of: child)
        indexServer()

        _ = try? await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertTrue(trashCalls.isEmpty)
        XCTAssertEqual(state(of: source), .active)
    }

    func testLegacyRecoveryRestoresARecordedChildMissingFromTheCompound() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        let keptChild = base.seedLink(digest: digest("child"), main: kept)
        let sourceChild = base.seedLink(digest: digest("child"), main: source)
        base.setStoredDetails([orientation], of: sourceChild)
        indexServer()
        XCTAssertTrue(
            mergeJournal.record([
                .init(
                    volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
                    members: [
                        .init(
                            link: source.nodeID,
                            moves: [
                                .init(from: source.nodeID, to: kept.nodeID, contentHash: hash("still")),
                                .init(from: sourceChild.nodeID, to: keptChild.nodeID, contentHash: hash("child")),
                            ])
                    ], trashedAt: 100)
            ]))
        base.personTrash(source)
        base.personTrash(sourceChild)
        let checker = CopyBoundaryChecker(
            base: base,
            trashedCompoundRewrite: { link, copy in
                guard link == source.nodeID, let copy else { return copy }
                return UploadRemoteCompound(
                    main: copy.main, related: [], tags: copy.tags, externalIdentifier: copy.externalIdentifier,
                    captureDate: copy.captureDate, modificationDate: copy.modificationDate)
            })

        let canEmpty = await finder(checker: checker).confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: sourceChild), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    func testRecoveryAttemptsRestoresWhenTheEvidenceWriteFails() async {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        server.personTrash(kept)
        server.personTrash(source)
        let journal = CopyStoppingJournal(base: mergeJournal, onRecord: {}, canWriteEvidence: false)

        let canEmpty = await finder(mergeJournal: journal).confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    func testMalformedVisibilityForOneIntentDoesNotBlockAnotherRestore() async throws {
        let base = try XCTUnwrap(server)
        let first = base.seedLink(digest: digest("first"))
        let firstSource = base.seedLink(digest: digest("first"))
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        indexServer()
        XCTAssertTrue(
            mergeJournal.record([
                pendingIntent(kept: first, duplicate: firstSource, seed: "first", trashedAt: 100),
                plainRecoveryIntent(kept: kept, source: source),
            ]))
        base.personTrash(firstSource)
        base.personTrash(kept)
        base.personTrash(source)
        let checker = CopyBoundaryChecker(base: base, malformedVisibilityFor: first.nodeID)
        var checking = finder(checker: checker)
        checking.keptReadRetryDelay = .zero

        _ = await checking.confirmNoPendingMerges()

        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.kept), [first.nodeID])
    }

    func testRecoveryRejectsContradictoryCaptureDatesOnTheKeeper() async {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        server.setFingerprint(.init(captureTime: Date(timeIntervalSince1970: 1_720_000_001)), of: kept)
        server.setFingerprint(.init(captureTime: Date(timeIntervalSince1970: 1_720_000_000)), of: source)
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        server.personTrash(source)

        let canEmpty = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    func testRecoveryRemembersAnAttachmentWhenItsGenericReadFails() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        base.personTrash(source)
        let video = base.seedLink(digest: digest("video"), main: source)
        base.personTrash(video)
        base.refusedRestores = [video.nodeID]
        let checker = CopyBoundaryChecker(base: base, trashedCompoundRewrite: { _, _ in nil })

        let canEmpty = await finder(checker: checker).confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(state(of: video), .trashed)
        XCTAssertTrue(mergeJournal.pendingMerges()?.first?.links.contains(video.nodeID) == true)
        base.refusedRestores = []
        _ = await finder.confirmNoPendingMerges()
        XCTAssertEqual(state(of: video), .active)
    }

    func testAnImplicitlyActiveSourceDoesNotPreventRestoringTheKeeper() async {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        indexServer()
        XCTAssertTrue(mergeJournal.record([plainRecoveryIntent(kept: kept, source: source)]))
        server.personTrash(source)
        server.personTrash(kept)
        server.setVisibility(
            .init(isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false), for: source.nodeID)

        let canEmpty = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: kept), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    /// The attached files with the same bytes: the file that stays must have every detail and every tag of the other.
    func testAMergeNeedsATwinWithEveryDetailOfTheAttachedFileThatLeaves() async throws {
        let rotation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        let place = StoredDetail(section: "Camera", field: "SubjectCoordinates", value: Data("[6]".utf8))
        let details: [(name: String, apply: (EditScenarioServer, PhotoUID) -> Void)] = [
            ("orientation", { $0.setStoredDetails([rotation], of: $1) }),
            ("stored field", { $0.setStoredDetails([place], of: $1) }),
            ("shown detail", { $0.setFingerprint(.init(device: "Camera", durationSeconds: 2), of: $1) }),
            ("tag", { $0.setTags([PhotoTag.livePhotos.rawValue], of: $1) }),
        ]
        for (name, apply) in details {
            for (holder, merges) in [("kept", true), ("source", false), ("unreadable", false), ("each", true)] {
                let base = EditScenarioServer()
                server = base
                let kept = base.seedLink(digest: digest("still"))
                let source = base.seedLink(digest: digest("still"))
                let twin = base.seedLink(digest: digest("video"), main: kept)
                let video = base.seedLink(digest: digest("video"), main: source)
                apply(base, holder == "source" ? video : twin)
                if holder == "unreadable" { base.makeDetailsUnreadable(of: video) }
                if holder == "each" {
                    // The same video twice under each photo: the plain one must not take the twin with the detail.
                    _ = base.seedLink(digest: digest("video"), main: kept)
                    apply(base, base.seedLink(digest: digest("video"), main: source))
                }
                indexServer()

                _ = try? await finder.merge(try await onlyGroup(), keeping: kept)

                XCTAssertEqual(trashCalls.count, merges ? 1 : 0, "\(name) \(holder)")
                XCTAssertEqual(state(of: source), merges ? .trashed : .active, "\(name) \(holder)")
                XCTAssertEqual(mergeJournal.pendingMerges(), [], "\(name) \(holder)")
            }
        }
    }

    /// Both copies have the same video with other details. The list and Merge All keep the copy whose video has more, also
    /// when the photos themselves are equal and the other one ranks first.
    @MainActor
    func testThePreselectionCountsTheDetailsOfTheAttachedFiles() async throws {
        let place = StoredDetail(section: "Location", field: "Latitude", value: Data("[47]".utf8))
        for (name, equalPhotos, richerVideo, losesNothing) in [
            ("best copy", false, 1, true), ("other copy", false, 0, false), ("equal photos", true, 1, true),
        ] {
            let base = EditScenarioServer()
            server = base
            let copies = (0..<2).map { _ in base.seedLink(digest: digest("still")) }
            for (index, copy) in copies.enumerated() {
                base.setFingerprint(equalPhotos || index == 1 ? described : bare, of: copy)
                let video = base.seedLink(digest: digest("video"), main: copy)
                if index == richerVideo { base.setStoredDetails([place], of: video) }
            }
            indexServer()
            let joined = EditScenarioDeviceIndex(server: base, requiredMains: Set(copies.map(\.nodeID)))
            let first = try await finder.duplicateGroups().groups.first
            let group = try XCTUnwrap(first)
            let ranked = await finder(checker: joined).rankedMembers(of: [group])
            let original = await finder.rankedMembers(of: [group])
            XCTAssertEqual(ranked[group.id], original[group.id], name)
            XCTAssertEqual(ranked[group.id]?.count, copies.count, name)
            let model = ExactDuplicatesModel(finder: finder)
            await model.load(checkAllGroups: true)
            if equalPhotos {
                XCTAssertEqual(model.groups.map(\.kept), [copies[1]])
                await model.mergeAll()
            } else {
                let item = { (uid: PhotoUID) in PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/heic") }
                let suggestions = model.keepSuggestions(in: .differing, item: item)
                XCTAssertEqual(suggestions.map(\.keep), [copies[1]], name)
                XCTAssertEqual(suggestions.map(\.givesUpDetails), [!losesNothing], name)
                _ = await model.confirm(suggestions, in: .differing, item: item)
            }
            XCTAssertEqual(copies.map(state(of:)), [.trashed, .active], name)
            XCTAssertEqual(mergeJournal.pendingMerges(), [], name)
        }
        // The connection goes between the photos and their files: no later group is tried.
        let base = EditScenarioServer()
        server = base
        let copies = (0..<2).map { _ in base.seedLink(digest: digest("still")) }
        base.setFingerprint(described, of: copies[0])
        let videos = copies.map { base.seedLink(digest: digest("video"), main: $0) }
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        let unavailable = CopyBoundaryChecker(
            base: base,
            compoundRewrite: { _, compound in
                base.failNextNodeRead(UploadError.retryableBackend(code: 503, message: ""))
                return compound
            })
        let unranked = await finder(checker: unavailable).rankedMembers(of: groups)
        XCTAssertTrue(unranked.isEmpty)
        XCTAssertEqual(base.readCounts.nodeCalls, 2, "one read of the mains and one of the files")
        let partial = finder(remote: MemberDroppingRemote(base: base, drop: videos[0]))
        let incomplete = await partial.rankedMembers(of: groups)
        XCTAssertTrue(incomplete.isEmpty, "a missing attachment cannot choose a keeper")
        let mixed = finder(remote: MemberDroppingRemote(base: base, drop: videos[0], changesVolume: true))
        let wrongVolume = await mixed.rankedMembers(of: groups)
        XCTAssertTrue(wrongVolume.isEmpty, "a matching link in another volume proves nothing")
        let other = try await base.compound(ofMainLink: copies[1].nodeID)
        let foreign = try XCTUnwrap(other?.main)
        for wrongMain in [true, false] {
            let mismatch = CopyBoundaryChecker(
                base: base,
                compoundRewrite: { id, read in
                    guard id == copies[0].nodeID, let read else { return read }
                    return UploadRemoteCompound(
                        main: wrongMain ? foreign : read.main, related: wrongMain ? read.related : [],
                        tags: read.tags, externalIdentifier: read.externalIdentifier, captureDate: read.captureDate,
                        modificationDate: read.modificationDate)
                })
            let order = await finder(checker: mismatch).rankedMembers(of: groups)
            XCTAssertTrue(order.isEmpty, "a different main or attachment count cannot choose a keeper")
        }
        let checker = CopyBoundaryChecker(
            base: base,
            compoundRewrite: { _, compound in
                base.isOffline = true
                return compound
            })
        let pages = PageCollector()
        await finder(checker: checker).rankMembers(of: groups) { await pages.add($0) }
        let lost = await pages.pages.map(\.connectionLost)
        XCTAssertEqual(lost, [true])
    }

    /// The person confirmed that details leave. A detail that another device adds after that was in no list, so the
    /// group stays, in both lists.
    @MainActor
    func testAConfirmedMergeGivesUpOnlyTheDetailsThatTheListRead() async throws {
        let place = StoredDetail(section: "Location", field: "Latitude", value: Data("[47]".utf8))
        let later = StoredDetail(section: "Camera", field: "Later", value: Data("[1]".utf8))
        for equalPhotos in [false, true] {
            for change in ["none", "attached file", "same detail on another file", "photo"] {
                let base = EditScenarioServer()
                server = base
                let copies = (0..<2).map { _ in base.seedLink(digest: digest("still")) }
                let videos = copies.map { base.seedLink(digest: digest("video"), main: $0) }
                let originals = copies.map { base.seedLink(digest: digest("original"), main: $0) }
                for (index, copy) in copies.enumerated() {
                    base.setFingerprint(equalPhotos || index == 1 ? described : bare, of: copy)
                }
                base.setStoredDetails([place], of: videos[0])
                // Each of the equal photos has a detail that the other one lacks, and the favorite ranks first.
                if equalPhotos {
                    base.setStoredDetails([orientation], of: videos[1])
                    try await base.markFavorite([copies[1]])
                }
                indexServer()
                let model = ExactDuplicatesModel(finder: finder)
                await model.load(checkAllGroups: true)
                let item = { (uid: PhotoUID) in PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/heic") }
                let choice = model.groups.first.flatMap(ExactDuplicatesModel.keepToConfirm)
                let suggestions = model.keepSuggestions(in: .differing, item: item)

                if change == "attached file" { base.setStoredDetails([place, later], of: videos[0]) }
                if change == "same detail on another file" { base.setStoredDetails([place], of: originals[0]) }
                if change == "photo" { base.setStoredDetails([later], of: copies[0]) }
                if equalPhotos {
                    await model.merge(confirming: try XCTUnwrap(choice))
                } else {
                    XCTAssertEqual(suggestions.map(\.keep), [copies[1]])
                    _ = await model.confirm(suggestions, in: .differing, item: item)
                }

                let name = "\(change), equal photos \(equalPhotos)"
                XCTAssertEqual(state(of: copies[0]), change == "none" ? .trashed : .active, name)
                XCTAssertEqual(state(of: copies[1]), .active, name)
                XCTAssertEqual(mergeJournal.pendingMerges(), [], name)
            }
        }
    }

    /// The copy that the screen marks stays. Files or details on another copy change the mark, never only the merge.
    @MainActor
    func testTheMergeKeepsTheCopyThatTheScreenMarks() async throws {
        let place = StoredDetail(section: "Location", field: "Latitude", value: Data("[47]".utf8))
        for richer in ["file", "file details", "stored field"] {
            let base = EditScenarioServer()
            server = base
            let copies = (0..<2).map { _ in base.seedLink(digest: digest("still")) }
            if richer == "file details" { _ = base.seedLink(digest: digest("video"), main: copies[0]) }
            if richer == "stored field" {
                base.setStoredDetails([place], of: copies[1])
            } else {
                let video = base.seedLink(digest: digest("video"), main: copies[1])
                base.setStoredDetails([place], of: video)
            }
            indexServer()
            let model = ExactDuplicatesModel(finder: finder)
            await model.load(checkAllGroups: true)
            let marked = try XCTUnwrap(model.groups.first?.kept)

            await model.merge(containing: marked)

            XCTAssertEqual(state(of: marked), .active, richer)
            XCTAssertEqual(marked, copies[1], richer)
            XCTAssertEqual(copies.map(state(of:)), [.trashed, .active], richer)
        }
        // The other copy gets a file after the screen marked the first one: nothing moves until the screen shows the
        // new mark.
        let base = EditScenarioServer()
        server = base
        let copies = (0..<2).map { _ in base.seedLink(digest: digest("still")) }
        indexServer()
        let model = ExactDuplicatesModel(finder: finder)
        await model.load(checkAllGroups: true)
        XCTAssertEqual(model.groups.map(\.kept), [copies[0]])
        _ = base.seedLink(digest: digest("video"), main: copies[1])

        await model.merge(containing: copies[0])

        XCTAssertEqual(copies.map(state(of:)), [.active, .active])
        XCTAssertEqual(model.groups.map(\.kept), [copies[1]])
        await model.merge(containing: copies[1])
        XCTAssertEqual(copies.map(state(of:)), [.trashed, .active])
    }

    /// Two identical copies and a third one with other details, whose file cannot be read. The mark does not wait for the
    /// third copy.
    @MainActor
    func testAnUnreadableCopyWithOtherDetailsKeepsTheWholeGroup() async throws {
        let place = StoredDetail(section: "Location", field: "Latitude", value: Data("[47]".utf8))
        for bothHaveTheFile in [false, true] {
            let base = EditScenarioServer()
            server = base
            let copies = (0..<3).map { _ in base.seedLink(digest: digest("still")) }
            for copy in copies.dropLast() { base.setFingerprint(described, of: copy) }
            if bothHaveTheFile { _ = base.seedLink(digest: digest("video"), main: copies[0]) }
            base.setStoredDetails([place], of: base.seedLink(digest: digest("video"), main: copies[1]))
            base.makeDetailsUnreadable(of: base.seedLink(digest: digest("video"), main: copies[2]))
            indexServer()
            let model = ExactDuplicatesModel(finder: finder)
            await model.load(checkAllGroups: true)
            XCTAssertEqual(model.groups.map(\.kept), [copies[1]])
            XCTAssertEqual(model.groups.compactMap(ExactDuplicatesModel.keepToConfirm), [], "no detail leaves")

            await model.mergeAll()

            XCTAssertEqual(copies.map(state(of:)), [.active, .active, .active])
            XCTAssertEqual(mergeJournal.pendingMerges(), [])
        }
    }

    /// Two attached files with the same bytes: a pairing in which each one finds every detail exists, but the first file
    /// must leave the twin that only the second one can use.
    func testAttachedFilesWithTheSameBytesFindThePairingThatLosesNothing() async throws {
        let first = StoredDetail(section: "Camera", field: "First", value: Data("[1]".utf8))
        let second = StoredDetail(section: "Camera", field: "Second", value: Data("[1]".utf8))
        let third = StoredDetail(section: "Camera", field: "Third", value: Data("[1]".utf8))
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        for (main, fields) in [(kept, [[first, second], [first, third]]), (source, [[first], [first, second]])] {
            for details in fields {
                server.setStoredDetails(Set(details), of: server.seedLink(digest: digest("video"), main: main))
            }
        }
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [source], keptDuplicates: [:]))
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    /// After the trash, the kept photo must still have the attached file with the recorded details, and a detail that
    /// another device adds to the file that left brings the copy back.
    func testTheCheckAfterAMergeAsksForTheDetailsOfTheAttachedFileThatStays() async throws {
        let base = try XCTUnwrap(server)
        let journal = mergeJournal
        let rotation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        let later = StoredDetail(section: "Camera", field: "Later", value: Data("[1]".utf8))
        let cases = [("unchanged", false), ("leaving file", true), ("staying file", true), ("no names", true)]
        for (name, returns) in cases {
            let kept = base.seedLink(digest: digest(name))
            let source = base.seedLink(digest: digest(name))
            let twin = base.seedLink(digest: digest("video \(name)"), main: kept)
            let video = base.seedLink(digest: digest("video \(name)"), main: source)
            base.setStoredDetails([rotation], of: twin)
            // These files differ from the video and have the details that it had.
            for main in [kept, source] { _ = base.seedLink(digest: digest("edit \(name)"), main: main) }
            indexServer()
            let groups = try await finder.duplicateGroups().groups
            let group = try XCTUnwrap(groups.first { $0.members.contains(kept) })
            let remote = AfterTrashRemote(base: base) {
                switch name {
                case "leaving file": base.setStoredDetails([later], of: video)
                case "staying file": base.setStoredDetails([], of: twin)
                case "no names":
                    guard var strict = journal.pendingMerges()?.first else { return XCTFail("no record") }
                    XCTAssertTrue(journal.clear([strict]))
                    strict.waivedDetails = nil
                    XCTAssertTrue(journal.record([strict]))
                default: break
                }
            }

            let trashes = trashCalls.count
            _ = try? await finder(remote: remote).merge(group, keeping: kept)
            // A check that restores a copy leaves the record for the next check.
            for _ in 0..<2 { _ = await finder.confirmNoPendingMerges() }

            XCTAssertEqual(trashCalls.count, trashes + 1, name)
            XCTAssertEqual(state(of: source), returns ? .active : .trashed, name)
            XCTAssertEqual(state(of: kept), .active, name)
            XCTAssertEqual(journal.pendingMerges(), [], name)
        }
    }

    private func plainRecoveryIntent(kept: PhotoUID, source: PhotoUID) -> ExactDuplicateMergeIntent {
        let content = hash("still")
        return ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: content, hashKeyEpoch: epoch,
            members: [
                .init(
                    link: source.nodeID,
                    moves: [
                        .init(from: source.nodeID, to: kept.nodeID, contentHash: content)
                    ])
            ], trashedAt: nil)
    }

    func testAnActiveOriginalWithAMissingRecordedChildDoesNotCompleteRecovery() async {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        let content = hash("still")
        var intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: content, hashKeyEpoch: epoch,
            members: [
                .init(link: source.nodeID, moves: [.init(from: source.nodeID, to: kept.nodeID, contentHash: content)])
            ],
            trashedAt: nil)
        intent.recoveryRequirements = [
            source.nodeID: .init(files: [
                .init(link: source.nodeID, hash: content), .init(link: "missing-child", hash: hash("video")),
            ])
        ]
        XCTAssertTrue(mergeJournal.record([intent]))

        let canEmpty = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [intent.key])
    }

    func testVersionOneIntentVerifiesLateCategoriesBeforeItCanClear() async throws {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        indexServer()
        let content = hash("still")
        // Produced by ExactDuplicateMergeJournalFileStore at ac1105b2, with markers for the scenario's IDs.
        let fixture = """
            [{"kept":"keeper-placeholder","trashedAt":100,"members":[{"link":"source-placeholder","moves":[{
            "contentHash":"hash-placeholder","to":"keeper-placeholder","from":"source-placeholder"}]}],
            "hashKeyEpoch":"epoch-placeholder","contentHash":"hash-placeholder","volumeID":"volume-placeholder"}]
            """
        let v1 = fixture.replacingOccurrences(of: "keeper-placeholder", with: kept.nodeID)
            .replacingOccurrences(of: "source-placeholder", with: source.nodeID)
            .replacingOccurrences(of: "hash-placeholder", with: content)
            .replacingOccurrences(of: "epoch-placeholder", with: epoch)
            .replacingOccurrences(of: "volume-placeholder", with: kept.volumeID)
        try Data(v1.utf8).write(to: directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName))
        server.setTags([9999], of: source)
        server.personTrash(source)

        let canEmpty = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    /// The reads name only links. While the own volume is another one or unknown, a merge starts nothing and a record of
    /// an earlier version stays as it is. It still recovers in its own volume.
    func testAMergeActsOnlyInTheOwnVolumeAndAnEarlierRecordRecoversThere() async throws {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        indexServer()
        let group = try await onlyGroup()
        let hash = hash("still")
        let record = """
            [{"kept":"\(kept.nodeID)","trashedAt":\(server.serverTime),"successors":[],"hashKeyEpoch":"\(epoch)",\
            "contentHash":"\(hash)","volumeID":"vol","members":[{"link":"\(source.nodeID)","moves":[\
            {"contentHash":"\(hash)","to":"\(kept.nodeID)","from":"\(source.nodeID)"}]}]}]
            """
        let elsewhere = finder(remote: OwnVolumeRemote(base: server, volumeID: "other"))
        let outcome = try await elsewhere.merge(group, keeping: kept)
        XCTAssertEqual(outcome, .skipped(.groupChanged))
        XCTAssertEqual(state(of: source), .active)

        let file = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        let unscoped = record.replacingOccurrences(of: #""volumeID":"vol""#, with: #""volumeID":"""#)
        try Data(unscoped.utf8).write(to: file)
        let unknown = await elsewhere.confirmNoPendingMerges()
        XCTAssertFalse(unknown)
        try Data(record.utf8).write(to: file)
        for link in [kept, source] { server.personTrash(link) }
        for volume in ["other", "", nil] {
            let checking = finder(remote: OwnVolumeRemote(base: server, volumeID: volume))
            let prompt = await RecentlyDeletedEmptying.Prompt.prepare(
                includesProtonTrash: true, checkingMergesWith: checking, accountDataDirectory: directory)
            XCTAssertEqual(prompt == .confirm, volume == "other")
            let canEmpty = await checking.confirmNoPendingMerges()
            XCTAssertEqual(canEmpty, volume == "other")
            XCTAssertEqual([kept, source].map(state(of:)), [.trashed, .trashed])
            XCTAssertEqual(try Data(contentsOf: file), Data(record.utf8))
            XCTAssertNil(mergeJournal.pendingMerges()?.first?.recoveryRequirements)
        }

        let recovered = await finder.confirmNoPendingMerges()

        XCTAssertTrue(recovered)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testPartialRecoveryDoesNotPoolTagsAndAlbumsAcrossDifferentMains() async {
        let kept = server.seedLink(digest: digest("still"))
        let tagged = server.seedLink(digest: digest("still"))
        let filed = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        indexServer()
        let members = [tagged, filed, source].map {
            ExactDuplicateMergeIntent.Member(
                link: $0.nodeID, moves: [.init(from: $0.nodeID, to: kept.nodeID, contentHash: hash("still"))])
        }
        let intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
            members: members, trashedAt: 100)
        XCTAssertTrue(mergeJournal.record([intent]))
        server.setTags([9999], of: tagged)
        server.setTags([9999], of: source)
        server.fileIntoOwnAlbum(filed)
        server.fileIntoOwnAlbum(source)
        server.personTrash(kept)
        server.personTrash(source)
        server.refusedRestores = [source.nodeID, kept.nodeID]

        let canEmpty = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: source), .trashed)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
    }

    func testRecoveryReportsTheMainThatVerifiesEveryRequirement() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let poorer = base.seedLink(digest: digest("still"))
        let holder = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        indexServer()
        let group = try await onlyGroup()
        let remote = AfterTrashRemote(base: base) {
            base.personTrash(kept)
            base.personRestore(poorer)
            base.personRestore(holder)
            base.fileIntoOwnAlbum(holder)
            base.setTags([9999], of: holder)
            base.fileIntoOwnAlbum(source)
            base.setTags([9999], of: source)
        }

        let result = try await finder(remote: remote).merge(group, keeping: kept)

        guard case .merged(let verified, let trashed, _) = result else {
            return XCTFail("The active main can hold the copies that left")
        }
        XCTAssertEqual(verified, holder)
        XCTAssertEqual(trashed, [source])
    }

    func testRecoveryRestoresRecordedChildrenOfMainsThatAreAlreadyActive() async {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        let keptVideo = server.seedLink(digest: digest("video"), main: kept)
        let sourceVideo = server.seedLink(digest: digest("video"), main: source)
        indexServer()
        let intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
            members: [
                .init(
                    link: source.nodeID,
                    moves: [
                        .init(from: source.nodeID, to: kept.nodeID, contentHash: hash("still")),
                        .init(from: sourceVideo.nodeID, to: keptVideo.nodeID, contentHash: hash("video")),
                    ])
            ], trashedAt: 100)
        XCTAssertTrue(mergeJournal.record([intent]))
        server.personTrash(keptVideo)
        server.personTrash(sourceVideo)

        _ = await finder.confirmNoPendingMerges()

        XCTAssertEqual(state(of: sourceVideo), .active)
    }

    func testRecoveryClearsAfterProvingTheOriginalSourceRestoredWithNewHashKeys() async throws {
        let base = try XCTUnwrap(server)
        let kept = base.seedLink(digest: digest("still"))
        let source = base.seedLink(digest: digest("still"))
        indexServer()
        base.personTrash(source)
        XCTAssertTrue(
            mergeJournal.record([pendingIntent(kept: kept, duplicate: source, seed: "still", trashedAt: 100)]))
        let checker = CopyBoundaryChecker(base: base, epoch: { "new-epoch" })
        let changed = finder(checker: checker)

        let canEmpty = await changed.confirmNoPendingMerges()
        let canEmptyAfterRestore = await changed.confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertTrue(canEmptyAfterRestore)
        XCTAssertEqual(state(of: source), .active)
    }

    func testFailedMergeReconciliationRequiresAnExplicitResultForEveryMember() async {
        let kept = server.seedLink(digest: digest("still"))
        let source = server.seedLink(digest: digest("still"))
        server.omitVisibility(of: [source.nodeID])

        let active = await finder.activeCopiesAfterFailedMerge([kept, source])

        XCTAssertNil(active)
    }

    func testTrashedSourcesWithLateAlbumsOrCategoriesReturnToTheLibrary() async throws {
        let base = try XCTUnwrap(server)
        for changesAlbum in [true, false] {
            let contents = digest("late membership \(changesAlbum)")
            let kept = base.seedLink(digest: contents)
            let source = base.seedLink(digest: contents)
            indexServer()
            let scan = try await finder.duplicateGroups { _ in }
            let group = try XCTUnwrap(scan.groups.first { $0.members.contains(kept) })
            let remote = AfterTrashRemote(base: base) {
                if changesAlbum { base.fileIntoOwnAlbum(source) } else { base.setTags([9999], of: source) }
            }
            _ = try? await finder(remote: remote).merge(group, keeping: kept)

            XCTAssertEqual(state(of: source), .active, "the late \(changesAlbum ? "album" : "category") stays")
            XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
        }
    }

    func testASuggestedGroupRefusesChangedKeeperTagsOrAlbums() async throws {
        let base = try XCTUnwrap(server)
        for changesAlbum in [true, false] {
            let hash = digest("suggested group \(changesAlbum)")
            let kept = base.seedLink(digest: hash)
            let source = base.seedLink(digest: hash)
            let metadata = ExactDuplicateFingerprint(device: "Camera", mimeType: "image/heic")
            base.setFingerprint(metadata, of: kept)
            base.setFingerprint(ExactDuplicateFingerprint(mimeType: "image/heic"), of: source)
            indexServer()
            let groups = try await finder.duplicateGroups { _ in }
            let original = try XCTUnwrap(groups.groups.first { $0.members.contains(kept) })
            let group = ExactDuplicateGroup(
                contentHash: original.contentHash, hashKeyEpoch: original.hashKeyEpoch,
                members: original.members, fingerprint: metadata)
            let checker = CopyBoundaryChecker(
                base: base,
                beforeSuccessors: {
                    if changesAlbum { base.fileIntoOwnAlbum(kept) } else { base.setTags([9999], of: kept) }
                })

            _ = await finder(checker: checker).merge([
                ExactDuplicateMergeRequest(group: group, suggestedKept: kept)
            ])

            XCTAssertEqual(state(of: source), .active)
        }
    }

    func testLargeGroupKeepsTheWholeGroupsBestCopyAcrossRequests() async throws {
        let copies = server.seedLinks(digests: Array(repeating: digest("still"), count: 150))
        let kept = try XCTUnwrap(copies.last)
        server.decorate(kept)
        server.fileIntoSharedAlbum(copies[1])
        server.setStoredDetails([orientation], of: kept)
        indexServer()
        let group = try await onlyGroup()
        let requests = try await marked(group)
        XCTAssertEqual(requests.first?.kept, kept)
        let remote = ChunkingTrashRemote(base: server)
        let answers = await finder(remote: remote).merge(requests)
        XCTAssertEqual(answers.count, 1)
        let moved = group.members.filter { $0 != kept }
        XCTAssertEqual(try answers.first?.get(), .merged(kept: kept, trashed: moved, keptDuplicates: [:]))
        XCTAssertEqual(copies.filter { state(of: $0) == .active }, [kept])
        XCTAssertEqual(trashCalls.count, 3)
        XCTAssertEqual(server.readCounts.albumListings, 1)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testLargeGroupStopsWhenALaterSourceChanges() async throws {
        let base = try XCTUnwrap(server)
        _ = base.seedLinks(digests: Array(repeating: digest("still"), count: 102))
        indexServer()
        let group = try await onlyGroup()
        let requests = try await marked(group)
        let kept = try XCTUnwrap(requests.first?.kept)
        let sources = group.members.filter { $0 != kept }
        let changed = sources[50]
        let remote = AfterTrashRemote(base: base) { base.setTags([9999], of: changed) }
        let answers = await finder(remote: remote).merge(requests)
        guard case .merged(let winner, let moved, let refused) = try answers.first?.get() else {
            return XCTFail("The first request already moved 50 copies")
        }
        XCTAssertEqual(winner, kept)
        XCTAssertEqual(moved, Array(sources.prefix(50)))
        XCTAssertEqual(Set(refused.keys), Set(sources.dropFirst(50)))
        XCTAssertTrue(sources.dropFirst(50).allSatisfy { state(of: $0) == .active })
        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])

        base.setTags([], of: changed)
        let remaining = try await onlyGroup()
        let run = ExactDuplicateMergeRun(members: remaining.members)
        let stop = AfterTrashRemote(base: base) { run.stopCopies() }
        let stopped = await finder(remote: stop).merge(try await marked(remaining), in: run)
        guard case .merged(_, let second, let waiting) = try stopped.first?.result.get() else {
            return XCTFail("Stopping must account for the finished request")
        }
        XCTAssertEqual(second.count, 50)
        XCTAssertEqual(waiting.count, 1)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        let last = try await onlyGroup()
        XCTAssertEqual(last.members.count, 2)
        _ = try await finder.merge(try await marked(last)).first?.get()
        XCTAssertEqual(group.members.filter { state(of: $0) == .active }.count, 1)
    }

    func testLargeGroupCarriesTheVideoBeforeAddingTheKeeperToAnAlbum() async throws {
        let setup = try copyingScenario()
        let others = server.seedLinks(digests: Array(repeating: digest("main"), count: 50))
        server.decorate(others[0], inSharedAlbum: false)
        server.setTags([PhotoTag.portraits.rawValue], of: setup.source)
        indexServer()
        let group = try await onlyGroup()
        let outcome = try await copyingFinder(setup.remote).merge(group, keeping: setup.kept)
        guard case .merged(let winner, let moved, let refused) = outcome else {
            return XCTFail("The marked copy can carry every file")
        }
        XCTAssertEqual(winner, setup.kept)
        XCTAssertEqual(Set(moved), Set(others + [setup.source]))
        XCTAssertTrue(refused.isEmpty)
        let photo = try XCTUnwrap(server.links.first { $0.linkID == winner.nodeID })
        XCTAssertTrue(photo.favorite)
        XCTAssertTrue(photo.tags.contains(PhotoTag.portraits.rawValue))
        XCTAssertTrue(photo.albums.contains { $0.albumID == "own-album" })
        let read = try await server.compound(ofMainLink: winner.nodeID)
        XCTAssertEqual(read?.related.count, 1)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testALargeGroupWithASharedPhotoKeepsACopyWhoseVideoItCannotTake() async throws {
        let copies = server.seedLinks(digests: Array(repeating: digest("still"), count: 52))
        let source = copies[1]
        let shared = try XCTUnwrap(copies.last)
        server.share(shared)
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 0, 0))
        _ = try remote.seed(Data("video bytes".utf8), under: source, in: directory)
        indexServer()

        let answers = await finder(remote: remote).merge(try await marked(try await onlyGroup()))

        guard case .merged(let kept, let moved, let reasons) = try answers.first?.get() else {
            return XCTFail("The group reports why its copies stay")
        }
        XCTAssertEqual(kept, shared)
        XCTAssertEqual(moved, [])
        XCTAssertEqual(reasons[source], .relatedFileWithoutTwin)
        XCTAssertEqual(Set(copies.dropLast().filter { $0 != source }.map { reasons[$0] }), [.keptWithItsGroup])
        XCTAssertEqual(server.uploadRequestCount, 0)
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testPartialRecoveryReportsTheCopyThatStayedInTheTrash() async throws {
        let kept = server.seedLink(digest: digest("still"))
        let restored = server.seedLink(digest: digest("still"))
        let moved = server.seedLink(digest: digest("still"))
        indexServer()
        server.trashAfterDuplicateTrash = kept.nodeID
        server.refusedRestores = [moved.nodeID]

        let result = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(state(of: kept), .trashed)
        XCTAssertEqual(state(of: restored), .active)
        XCTAssertEqual(state(of: moved), .trashed)
        guard case .merged(let activeKeeper, let trashed, _) = result else {
            return XCTFail("The result must include the copy that remained in the trash")
        }
        XCTAssertEqual(activeKeeper, restored)
        XCTAssertEqual(trashed, [moved])
    }

    func testSuccessfulTrashReportsOnlyTheCopiesThatStayedInTheTrash() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let moved = server.seedLink(digest: digest("a"))
        let restored = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        let base = try XCTUnwrap(server)
        let remote = AfterTrashRemote(base: base) { base.personRestore(restored) }

        if case .merged(_, let trashed, let keptDuplicates) = try await finder(remote: remote).merge(
            group, keeping: kept)
        {
            XCTAssertEqual(trashed, [moved])
            XCTAssertNotNil(keptDuplicates[restored])
        } else {
            XCTFail("The merge moved one copy")
        }
        XCTAssertEqual(state(of: restored), .active)
        for event in ["restored", "failed", "unanswered", "unproven", "unlisted", "kept left", "kept left last"] {
            let library = EditScenarioServer()
            server = library
            library.seedLinks(digests: Array(repeating: digest("a"), count: 52))
            indexServer()
            let large = try await onlyGroup()
            let requests = try await marked(large)
            let winner = try XCTUnwrap(requests.first?.kept)
            let others = large.members.filter { $0 != winner }
            let last = try XCTUnwrap(others.last)
            let finished: @Sendable () -> Bool = {
                library.links.contains { $0.linkID == last.nodeID && $0.state == .trashed }
            }
            let between = AfterTrashRemote(base: library) {
                if event == "failed" { library.failNextTrash() }
                guard finished() else { return }
                if event == "restored" { library.personRestore(others[0]) }
                if event == "kept left" { library.personTrash(winner) }
            }
            let answers = CopyBoundaryChecker(
                base: library,
                visibilityRead: { links in
                    guard links.contains(others[0].nodeID), finished() else { return }
                    if event == "unanswered" { library.failNextVisibilityReads(1) }
                    if event == "kept left last" { library.personTrash(winner) }
                },
                visibilityRewrite: { links, answer in
                    guard links.contains(others[0].nodeID), finished() else { return answer }
                    var answer = answer
                    if event == "unproven" { answer[winner.nodeID] = .init(isActive: true, mainPhotoLinkID: nil) }
                    if event == "unlisted" { answer[winner.nodeID] = nil }
                    return answer
                })
            var merging = finder(remote: between, checker: answers)
            merging.keptReadRetryDelay = .zero
            let result = await merging.merge(requests)
            if event.hasPrefix("un") {
                XCTAssertNil(try? result.first?.get(), "Only a stated answer confirms the merge")
                continue
            }
            guard case .success(.merged(let keeper, let moved, let stayed)) = result.first else {
                XCTFail("Report the confirmed part of the merge")
                continue
            }
            let active = others.filter { state(of: $0) == .active }
            XCTAssertEqual(active, ["restored": [others[0]], "failed": [last], "kept left": [last]][event] ?? [])
            XCTAssertEqual(moved, others.filter { !active.contains($0) }, event)
            XCTAssertEqual(keeper, event == "kept left" ? last : winner)
            XCTAssertEqual(Set(stayed.keys), Set(active).subtracting([keeper]), event)
        }
    }

    func testATrashThatLeavesADuplicateInTheLibraryStillReportsTheFailure() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let moved = server.seedLink(digest: digest("a"))
        let left = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        server.failNextTrash(leaving: left.nodeID)

        do {
            _ = try await finder.merge(group, keeping: kept)
            XCTFail("A duplicate stayed in the library, so a retry has to merge it")
        } catch {}

        XCTAssertEqual(state(of: kept), .active)
        XCTAssertEqual(state(of: moved), .trashed)
        XCTAssertEqual(state(of: left), .active)
        XCTAssertEqual(restores, [])
        let refreshed = try await onlyGroup()
        let retry = try await finder.merge(refreshed, keeping: kept)
        XCTAssertEqual(retry, .merged(kept: kept, trashed: [left], keptDuplicates: [:]))
        XCTAssertEqual(violations, [])
    }

    func testTheNextScanRestoresTheDuplicateWhenTheProcessEndedBetweenTheTrashAndItsCheck() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        let keptSource = row("asset-2", names: kept.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        server.trashAfterDuplicateTrash = kept.nodeID
        let stopping = TrashStoppingRemote(base: server)
        let first = finder(remote: stopping)
        let requests = requestsFor([(group, kept)])
        let merge = Task { await first.merge(requests) }
        await stopping.gate.waitForArrival()
        XCTAssertEqual(state(of: duplicate), .trashed)
        XCTAssertEqual(state(of: kept), .trashed)

        // The process ends here. The next launch reads the same files with a new finder.
        _ = try await finder().duplicateGroups()

        XCTAssertEqual(state(of: duplicate), .active, "one copy stays")
        XCTAssertEqual(state(of: kept), .trashed)
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, duplicate.nodeID, "the row moves back")
        XCTAssertEqual(store.record(for: keptSource)?.remoteLinkID, duplicate.nodeID, "no row names a trashed photo")
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
        stopping.gate.open()
        _ = await merge.value
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, duplicate.nodeID)
        XCTAssertEqual(violations, [])
    }

    func testTheNextScanRestoresTheDuplicateWhenEveryReadOfTheKeptPhotoAfterTheTrashFailed() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        server.trashAfterDuplicateTrash = kept.nodeID
        server.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts
        var finder = finder()
        finder.keptReadRetryDelay = .zero

        do {
            _ = try await finder.merge(group, keeping: kept)
            XCTFail("The merge cannot tell whether the kept photo stayed")
        } catch {}
        XCTAssertEqual(state(of: duplicate), .trashed)
        XCTAssertEqual(state(of: kept), .trashed)

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(state(of: duplicate), .active, "one copy stays")
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, duplicate.nodeID, "the row moves back")
        let stepsBefore = server.steps.count
        _ = try await finder.duplicateGroups()
        XCTAssertEqual(server.steps.count, stepsBefore, "the resolved merge is no longer pending")
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
        XCTAssertEqual(violations, [])
    }

    func testARestoreWhoseAnswerFailsAfterItMovedTheDuplicateBackStillMovesTheRowsBack() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        server.trashAfterDuplicateTrash = kept.nodeID
        server.applyNextRestoreThenFail()

        let outcome = try await finder.merge(group, keeping: kept)

        XCTAssertEqual(outcome, .skipped(.keptLeftLibraryDuringMerge))
        XCTAssertEqual(state(of: duplicate), .active, "one copy stays")
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, duplicate.nodeID, "the row moves back")
        XCTAssertEqual(violations, [])
    }

    func testAPendingMergeRestoresAKeptPhotoTrashedAtTheMergeAndLeavesOneTrashedLongAfter() async throws {
        for deletedLongAfter in [false, true] {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("a"))
            let duplicate = base.seedLink(digest: digest("a"))
            let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
            indexServer()
            let remote = BeforeTrashRemote(base: base) { _ in
                base.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts
            }
            var merging = finder(remote: remote)
            merging.keptReadRetryDelay = .zero
            let result = await merging.merge(requestsFor([(try await onlyGroup(), kept)]))[0]
            XCTAssertThrowsError(try result.get(), "the merge cannot tell whether the kept photo stayed")
            // The person empties the trash, so the server no longer knows the trashed duplicate. Another device
            // trashes the kept photo at the time of the merge, or the person deletes it long after.
            base.personEmptyTrash()
            if deletedLongAfter { base.serverTime += 2 * ExactDuplicateFinder.deviceClockTrashWindow }
            base.personTrash(kept)

            _ = try await finder.duplicateGroups()

            XCTAssertEqual(state(of: kept), deletedLongAfter ? .trashed : .active, "only a later deletion stays")
            XCTAssertEqual(store.record(for: source)?.remoteLinkID, kept.nodeID, "the row names the kept photo")
            XCTAssertEqual(restores, deletedLongAfter ? [] : ["person restore \(kept.nodeID)"])
            XCTAssertEqual(
                mergeJournal.pendingMerges()?.map(\.kept), deletedLongAfter ? [kept.nodeID] : [],
                "only a merge without a verified holder remains")
        }
    }

    func testAPendingMergeWhosePhotosAllLeftTheServerCannotConfirmRecovery() async throws {
        let kept = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        server.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts
        var finder = finder()
        finder.keptReadRetryDelay = .zero
        do {
            _ = try await finder.merge(group, keeping: kept)
            XCTFail("The merge cannot tell whether the kept photo stayed")
        } catch {}
        // The person deletes the kept photo and empties the trash: the server knows no photo of the merge anymore.
        server.personTrash(kept)
        server.personEmptyTrash()

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.kept), [kept.nodeID])
        XCTAssertEqual(restores, [])
    }

    func testAnOfflineScanStopsRecoveryAfterOneIntent() async throws {
        var intents: [ExactDuplicateMergeIntent] = []
        for seed in ["a", "b", "c"] {
            let kept = server.seedLink(digest: digest(seed))
            let duplicate = server.seedLink(digest: digest(seed))
            intents.append(
                ExactDuplicateMergeIntent(
                    volumeID: "vol", kept: kept.nodeID, contentHash: hash(seed), hashKeyEpoch: epoch,
                    members: [.init(link: duplicate.nodeID, moves: [])], trashedAt: nil))
        }
        indexServer()
        // The app ended during a merge of three groups, before their check.
        XCTAssertTrue(mergeJournal.record(intents))
        for intent in intents {
            server.setVisibilityError(URLError(.notConnectedToInternet), whenAskingFor: intent.kept)
        }
        var finder = finder()
        finder.keptReadRetryDelay = .zero
        let readsBefore = server.readCounts.visibility

        do {
            _ = try await finder.duplicateGroups()
            XCTFail("The scan cannot read the library offline")
        } catch {}

        XCTAssertEqual(
            server.readCounts.visibility - readsBefore, ExactDuplicateFinder.keptReadAttempts + 1,
            "one intent with its retries, then the read of the scan")
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 3, "the merges wait for the next scan")
    }

    func testAMergeKeepsADamagedJournalAndLeavesEveryCopyActive() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        let damaged = Data("not a journal".utf8)
        let url = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        try damaged.write(to: url)

        let result = await finder.merge(requestsFor([(group, kept)]))

        XCTAssertThrowsError(try result[0].get()) { error in
            XCTAssertEqual(error as? UploadError, .internalFailure(.duplicateMergeJournalNotUpdated))
        }
        XCTAssertEqual(state(of: kept), .active)
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testAPendingMergeLeavesAKeptPhotoThatThePersonTrashedLongAfterTheMerge() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        server.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts
        var finder = finder()
        finder.keptReadRetryDelay = .zero
        do {
            _ = try await finder.merge(group, keeping: kept)
            XCTFail("The merge cannot tell whether the kept photo stayed")
        } catch {}
        server.serverTime += 2 * 3600
        server.personTrash(kept)

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(state(of: kept), .trashed, "the person's deletion stays")
        XCTAssertEqual(state(of: duplicate), .trashed)
        XCTAssertEqual(restores, [])
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testUnreadableDetailsAfterADeliberateDeletionRequireTheSameTrashAndTheOriginalSource() async throws {
        for (delay, unreadableKeeper, change) in [
            (Int64(7200), true, false), (7200, false, false), (90000, true, false), (90000, false, false),
            (7200, true, true),
        ] {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("a"))
            let source = base.seedLink(digest: digest("a"))
            let intent = pendingIntent(kept: kept, duplicate: source, seed: "a", trashedAt: base.serverTime)
            base.personTrash(source)
            base.serverTime += delay
            base.personTrash(kept)
            base.makeDetailsUnreadable(of: unreadableKeeper ? kept : source)
            let changed = CopyEvidenceSwitch()
            let checker = CopyBoundaryChecker(
                base: base,
                visibilityRead: { _ in
                    guard change, !changed.isSet,
                        base.links.contains(where: { $0.linkID == source.nodeID && $0.state == .active })
                    else { return }
                    changed.set()
                    base.personRestore(kept)
                    base.serverTime += 60
                    base.personTrash(kept)
                })
            XCTAssertTrue(mergeJournal.record([intent]))
            let allowed = await finder(checker: checker).confirmNoPendingMerges()
            XCTAssertEqual(changed.isSet, change)
            XCTAssertEqual(state(of: source), .active)
            XCTAssertEqual(state(of: kept), .trashed)
            XCTAssertEqual(allowed, !change, "delay=\(delay), keeper=\(unreadableKeeper)")
            if change { XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1) }
        }
    }

    /// The person's later deletion stands only when the kept photo provably held everything of the deleted copies.
    func testALaterDeletionWithoutCompleteProofBringsACopyBack() async throws {
        let detail = StoredDetail(section: "Camera", field: "Later", value: Data("[6]".utf8))
        for name in [
            "missing file", "late file", "given-up detail", "incomplete evidence", "unknown trash time",
            "late key change", "late unreadable details",
        ] {
            let base = EditScenarioServer()
            server = base
            let kept = base.seedLink(digest: digest("a"))
            let donor = base.seedLink(digest: digest("a"))
            let undated = name == "unknown trash time" ? base.seedLink(digest: digest("a")) : nil
            for copy in [donor, undated].compactMap({ $0 }) { base.personTrash(copy) }
            base.serverTime += 7200
            base.personTrash(kept)
            let changed = CopyEvidenceSwitch()
            var checker = CopyBoundaryChecker(base: base, epoch: { changed.isSet ? "new-epoch" : "scenario-epoch" })
            var intent = pendingIntent(kept: kept, duplicate: donor, and: undated, seed: "a", trashedAt: nil)
            let video = digest("video")
            var beforeTheLastRead: (@Sendable () -> Void)?
            switch name {
            case "missing file": _ = base.seedLink(digest: video, main: donor)
            case "late file": beforeTheLastRead = { _ = base.seedLink(digest: video, main: donor) }
            case "given-up detail":
                base.setStoredDetails([detail], of: donor)
                intent.waivedDetails = try ExactDuplicateMergeIntent.RecoveryRequirements.detailDigests([detail])
            case "incomplete evidence":
                intent.recoveryRequirements = [:]
                intent.recoveryRequiresOriginals = true
            case "late key change": beforeTheLastRead = { changed.set() }
            case "late unreadable details": beforeTheLastRead = { base.makeDetailsUnreadable(of: donor) }
            default:
                checker.visibilityRewrite = { _, answer in
                    var answer = answer
                    if let undated, answer[undated.nodeID]?.isActive == false {
                        answer[undated.nodeID]?.trashTime = nil
                    }
                    return answer
                }
            }
            if let beforeTheLastRead {
                base.afterNextVisibilityRead { base.afterNextVisibilityRead(beforeTheLastRead) }
            }
            XCTAssertTrue(mergeJournal.record([intent]), name)
            await finder(checker: checker).resolvePendingMerges()
            XCTAssertEqual(state(of: donor), .active, name)
            XCTAssertEqual(state(of: kept), .trashed, name)
            XCTAssertEqual(mergeJournal.pendingMerges(), [], name)
        }
    }

    func testTheLastOfTwoOppositeMergesRestoresACopyAfterRestart() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        server.setFavorite(true, of: second)
        indexServer()
        let group = try await onlyGroup()
        let folder = directory.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let otherJournal = ExactDuplicateMergeJournalFileStore(accountDataDirectory: folder)
        let other = finder(mergeJournal: otherJournal)
        let base = try XCTUnwrap(server)
        let delayed = BeforeTrashRemote(base: base) { _ in
            // A change after one request leaves makes the other device rank the opposite copy first.
            base.setFavorite(false, of: second)
            do {
                _ = try await other.merge(group, keeping: first)
                XCTAssertEqual(otherJournal.pendingMerges(), [])
            } catch { XCTFail("\(error)") }
            base.serverTime += ExactDuplicateFinder.concurrentTrashWindow
            base.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts
        }
        var device = finder(remote: delayed)
        device.keptReadRetryDelay = .zero
        _ = await device.merge(requestsFor([(group, second)]))
        XCTAssertEqual(state(of: first), .trashed)
        XCTAssertEqual(state(of: second), .trashed)
        await finder.resolvePendingMerges()
        XCTAssertEqual(state(of: first), .active)
        // The source alone cannot prove the original favourite. Both copies return before the next check.
        XCTAssertEqual(state(of: second), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
        let verified = await finder.confirmNoPendingMerges()
        XCTAssertTrue(verified)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    /// A merge whose check failed, so it waits in the journal. Within the window, another device trashes the kept
    /// photo, after it uploaded `edit` with a lineage marker that names the kept photo, unless `editedBeforeMerge`
    /// uploaded the edit while the kept photo was in the library. The edit holds a related file for each of
    /// `editFiles`. With `withVideo`, both copies carry the same video.
    private func pendingMergeReplacedByEdit(
        editFiles: [String], withVideo: Bool = false, editedBeforeMerge: Bool = false,
        incompleteLineageAtMerge: Bool = false
    ) async throws -> (kept: PhotoUID, duplicate: PhotoUID, edit: PhotoUID, finder: ExactDuplicateFinder) {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        if withVideo {
            for main in [kept, duplicate] { _ = server.seedLink(digest: digest("video"), main: main) }
        }
        func uploadEdit() -> PhotoUID {
            let edit = server.seedLink(digest: digest("a edited"))
            for file in editFiles { _ = server.seedLink(digest: digest(file), main: edit) }
            server.markReplaces([kept.nodeID], by: edit)
            return edit
        }
        let earlierEdit = editedBeforeMerge ? uploadEdit() : nil
        indexServer()
        let group = try await onlyGroup()
        server.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts
        var finder = finder()
        finder.keptReadRetryDelay = .zero
        if incompleteLineageAtMerge { server.configureLineageIndex(incomplete: .successors) }
        do {
            _ = try await finder.merge(group, keeping: kept)
            XCTFail("The merge cannot tell whether the kept photo stayed")
        } catch {}
        server.configureLineageIndex()
        let edit = earlierEdit ?? uploadEdit()
        server.personTrash(kept)
        return (kept, duplicate, edit, finder)
    }

    func testAPendingMergeLeavesTheDuplicateInTheTrashWhenAnEditReplacedTheKeptPhoto() async throws {
        for bound in [false, true] {
            server = EditScenarioServer()
            let (kept, duplicate, edit, finder) = try await pendingMergeReplacedByEdit(editFiles: ["a"])
            let owner = bound ? row("asset", names: kept.nodeID, contentHash: hash("a")) : nil

            _ = try await finder.duplicateGroups()

            if let owner {
                XCTAssertEqual(state(of: duplicate), .active)
                XCTAssertEqual(store.record(for: owner)?.remoteLinkID, duplicate.nodeID)
            } else {
                XCTAssertEqual(state(of: duplicate), .trashed, "no unedited copy returns next to the edit")
                XCTAssertEqual(restores, [])
            }
            XCTAssertEqual(state(of: kept), .trashed)
            XCTAssertEqual(state(of: edit), .active)
            XCTAssertEqual(mergeJournal.pendingMerges(), [], "the check ends")
            XCTAssertEqual(violations, [])
        }
    }

    func testAnEditMustNotHideTheLossOfAnActiveBackupAtTheFinalRead() async throws {
        let (kept, source, edit, _) = try await pendingMergeReplacedByEdit(editFiles: ["a"])
        server.personRestore(source)
        server.setFavorite(true, of: kept)
        server.setFavorite(true, of: edit)
        server.refusedRestores = [kept.nodeID]
        row("asset", names: source.nodeID, contentHash: hash("a"))
        let limit = UploadDedupePipeline.protonDuplicateBatchSize
        for (extra, hide) in [(0, true), (limit, true), (0, false)] {
            for index in 0..<extra { _ = server.seedLink(digest: digest("extra-\(index)"), main: edit) }
            let files = Set(server.links.filter { $0.mainLinkID == edit.nodeID }.map(\.linkID))
            let checker = CopyBoundaryChecker(
                base: server,
                visibilityRewrite: { links, answer in
                    var result = answer
                    result[edit.nodeID]?.relatedPhotoLinkIDs = files
                    result[source.nodeID]?.relatedPhotoLinkIDs = []
                    if hide, links.contains(kept.nodeID), !files.isDisjoint(with: links) { result[source.nodeID] = nil }
                    return result
                })
            var checking = finder(checker: checker)
            checking.keptReadRetryDelay = .zero
            let clear = await checking.confirmNoPendingMerges()
            XCTAssertEqual(clear, !hide, "extra files: \(extra)")
        }
        XCTAssertEqual(state(of: kept), .trashed)
    }

    func testAnEditWithoutExplicitPhotoStateCannotStandForTheKeeperDuringRecovery() async throws {
        let (_, duplicate, edit, finder) = try await pendingMergeReplacedByEdit(editFiles: ["a"])
        server.setVisibility(
            .init(isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false), for: edit.nodeID)
        let pending = try XCTUnwrap(mergeJournal.pendingMerges())
        XCTAssertEqual(pending.count, 1)

        await finder.resolvePendingMerges()

        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), pending.map(\.key))
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])

        server.setVisibility(
            .init(isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: true), for: edit.nodeID)
        await finder.resolvePendingMerges()

        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
    }

    func testAPendingMergeLeavesTheDuplicateInTheTrashWhenTheEditHoldsEveryFileOfIt() async throws {
        let (_, duplicate, _, finder) = try await pendingMergeReplacedByEdit(
            editFiles: ["a", "video"], withVideo: true)

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(state(of: duplicate), .trashed)
        XCTAssertEqual(restores, [])
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        XCTAssertEqual(violations, [])
    }

    func testAPendingMergeRestoresTheDuplicateWhenTheReplacementLacksTheBytesOfTheGroup() async throws {
        try await assertRestoresTheDuplicate(editFiles: ["a earlier edit"], withVideo: false)
    }

    func testAPendingMergeRestoresTheDuplicateWhenTheEditLacksTheVideoOfIt() async throws {
        try await assertRestoresTheDuplicate(editFiles: ["a"], withVideo: true)
    }

    private func assertRestoresTheDuplicate(
        editFiles: [String], withVideo: Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let (kept, duplicate, _, finder) = try await pendingMergeReplacedByEdit(
            editFiles: editFiles, withVideo: withVideo)

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(
            state(of: duplicate), .active, "one copy of every file stays in the library", file: file, line: line)
        let expected = [duplicate] + (withVideo ? [kept] : [])
        XCTAssertEqual(restores, expected.map { "person restore \($0.nodeID)" }, file: file, line: line)
        XCTAssertEqual(mergeJournal.pendingMerges(), [], file: file, line: line)
        XCTAssertEqual(violations, [], file: file, line: line)
    }

    func testAPendingMergeRestoresTheDuplicateWhenTheEditReplacedTheKeptPhotoBeforeTheMerge() async throws {
        // The person edited the photo, restored the earlier version, and merged it with its copy. Another device kept
        // the copy and trashed the earlier version at the same moment.
        let (kept, duplicate, _, finder) = try await pendingMergeReplacedByEdit(
            editFiles: ["a"], editedBeforeMerge: true)

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(state(of: duplicate), .active, "an edit that predates the merge proves nothing")
        XCTAssertEqual(state(of: kept), .trashed)
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
        XCTAssertEqual(violations, [])
    }

    func testAPendingMergeRestoresTheDuplicateWhenTheLineageIndexWasIncompleteAtTheMerge() async throws {
        // An incomplete index could miss an edit that predates the merge, so no later edit proves anything.
        let (_, duplicate, _, finder) = try await pendingMergeReplacedByEdit(
            editFiles: ["a"], incompleteLineageAtMerge: true)

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
        XCTAssertEqual(violations, [])
    }

    func testAPendingMergeRestoresTheDuplicateWhenTheLineageReadFails() async throws {
        let (_, duplicate, _, finder) = try await pendingMergeReplacedByEdit(editFiles: ["a"])
        server.configureLineageIndex(failing: true)

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(state(of: duplicate), .active, "a read that proves nothing restores a copy")
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
        let canEmpty = await finder.confirmNoPendingMerges()
        XCTAssertTrue(canEmpty)
        XCTAssertEqual(violations, [])
    }

    func testAPendingMergeWaitsWhenSuccessorVisibilityCannotBeDecoded() async throws {
        let (_, duplicate, edit, finder) = try await pendingMergeReplacedByEdit(editFiles: ["a"])
        server.setVisibilityError(
            DecodingError.typeMismatch([String].self, .init(codingPath: [], debugDescription: "Invalid links array")),
            whenAskingFor: edit.nodeID)
        let pending = mergeJournal.pendingMerges()

        await finder.resolvePendingMerges()

        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), pending?.map(\.key))
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
    }

    func testAPendingMergeWaitsWhenTheConnectionFailsDuringTheEditCheck() async throws {
        let (_, duplicate, _, finder) = try await pendingMergeReplacedByEdit(editFiles: ["a"])
        server.configureLineageIndex(failing: true, error: URLError(.notConnectedToInternet))

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"], "the restore can succeed after a failed read")
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1, "the merge waits for the next check")
        XCTAssertEqual(violations, [])
    }

    /// A pending merge of `kept` and `duplicate`, recorded at the device time `trashedAt`.
    private func pendingIntent(
        kept: PhotoUID, duplicate: PhotoUID, and other: PhotoUID? = nil, seed: String, trashedAt: Int64?
    ) -> ExactDuplicateMergeIntent {
        ExactDuplicateMergeIntent(
            volumeID: "vol", kept: kept.nodeID, contentHash: hash(seed), hashKeyEpoch: epoch,
            members: [duplicate, other].compactMap { $0 }.map {
                .init(link: $0.nodeID, moves: [.init(from: $0.nodeID, to: kept.nodeID, contentHash: hash(seed))])
            },
            trashedAt: trashedAt)
    }

    func testRecoveryKeepsTheIntentWhenOnlyAStillPhotoReturns() async {
        let kept = server.seedLink(digest: digest("still"))
        let still = server.seedLink(digest: digest("still"))
        let live = server.seedLink(digest: digest("still"))
        let keptVideo = server.seedLink(digest: digest("video"), main: kept)
        let liveVideo = server.seedLink(digest: digest("video"), main: live)
        let intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
            members: [
                .init(
                    link: still.nodeID,
                    moves: [
                        .init(from: still.nodeID, to: kept.nodeID, contentHash: hash("still"))
                    ]),
                .init(
                    link: live.nodeID,
                    moves: [
                        .init(from: live.nodeID, to: kept.nodeID, contentHash: hash("still")),
                        .init(from: liveVideo.nodeID, to: keptVideo.nodeID, contentHash: hash("video")),
                    ]),
            ], trashedAt: server.serverTime)
        server.personTrash(live)
        server.personTrash(kept)
        server.refusedRestores = [live.nodeID, kept.nodeID]
        XCTAssertTrue(mergeJournal.record([intent]))

        let canEmpty = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(state(of: still), .active)
        XCTAssertEqual(state(of: live), .trashed)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [intent.key])
    }

    func testRecoveryKeepsTheIntentWhenAnActiveKeeperLostARelatedFile() async {
        let kept = server.seedLink(digest: digest("still"))
        let live = server.seedLink(digest: digest("still"))
        let keptVideo = server.seedLink(digest: digest("video"), main: kept)
        let liveVideo = server.seedLink(digest: digest("video"), main: live)
        let intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
            members: [
                .init(
                    link: live.nodeID,
                    moves: [
                        .init(from: live.nodeID, to: kept.nodeID, contentHash: hash("still")),
                        .init(from: liveVideo.nodeID, to: keptVideo.nodeID, contentHash: hash("video")),
                    ])
            ], trashedAt: server.serverTime)
        server.personTrash(live)
        server.serverTime += 2 * ExactDuplicateFinder.concurrentTrashWindow
        server.personTrash(kept)
        server.personTrash(keptVideo)
        server.reportsTrashTimeOfRestoredLinks = true
        server.personRestore(kept)
        server.refusedRestores = [live.nodeID]
        XCTAssertTrue(mergeJournal.record([intent]))

        let canEmpty = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmpty)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [intent.key])
    }

    func testRecoveryProvesRepeatedRelatedFilesAcrossActiveCompounds() async {
        await assertRecoveryProvesRepeatedRelatedFiles(replacedByEdit: false)
    }

    func testRecoveryRequiresEveryRelatedDestinationEvenWhenAnEditReplacedTheKeeper() async {
        await assertRecoveryProvesRepeatedRelatedFiles(replacedByEdit: true)
    }

    private func assertRecoveryProvesRepeatedRelatedFiles(replacedByEdit: Bool) async {
        let kept = server.seedLink(digest: digest("still"))
        let first = server.seedLink(digest: digest("still"))
        let second = server.seedLink(digest: digest("still"))
        let firstTwin = server.seedLink(digest: digest("video"), main: kept)
        let secondTwin = server.seedLink(digest: digest("video"), main: kept)
        let firstVideo = server.seedLink(digest: digest("video"), main: first)
        let secondVideo = server.seedLink(digest: digest("video"), main: second)
        if replacedByEdit {
            let edit = server.seedLink(digest: digest("edited still"))
            _ = server.seedLink(digest: digest("still"), main: edit)
            _ = server.seedLink(digest: digest("video"), main: edit)
            server.markReplaces([kept.nodeID], by: edit)
        }
        let intent = ExactDuplicateMergeIntent(
            volumeID: kept.volumeID, kept: kept.nodeID, contentHash: hash("still"), hashKeyEpoch: epoch,
            members: [
                .init(
                    link: first.nodeID,
                    moves: [
                        .init(from: first.nodeID, to: kept.nodeID, contentHash: hash("still")),
                        .init(from: firstVideo.nodeID, to: firstTwin.nodeID, contentHash: hash("video")),
                    ]),
                .init(
                    link: second.nodeID,
                    moves: [
                        .init(from: second.nodeID, to: kept.nodeID, contentHash: hash("still")),
                        .init(from: secondVideo.nodeID, to: secondTwin.nodeID, contentHash: hash("video")),
                    ]),
            ], trashedAt: server.serverTime, successors: [])
        let videoOwner = row("second", names: secondTwin.nodeID, contentHash: hash("video"))
        for uid in [kept, second] { server.personTrash(uid) }
        server.refusedRestores = [kept.nodeID, second.nodeID]
        XCTAssertTrue(mergeJournal.record([intent]))

        let canEmptyEarly = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmptyEarly)
        XCTAssertEqual(store.record(for: videoOwner)?.remoteLinkID, secondTwin.nodeID)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [intent.key])

        server.refusedRestores = [kept.nodeID]
        let canEmptyWithSeparateHolders = await finder.confirmNoPendingMerges()

        XCTAssertFalse(canEmptyWithSeparateHolders)
        XCTAssertEqual(store.record(for: videoOwner)?.remoteLinkID, secondTwin.nodeID)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [intent.key])

        server.refusedRestores = []
        let canEmptyAfterKeeperReturns = await finder.confirmNoPendingMerges()

        XCTAssertTrue(canEmptyAfterKeeperReturns)
        XCTAssertEqual(store.record(for: videoOwner)?.remoteLinkID, secondTwin.nodeID)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testAPendingMergeWithARelatedLinkLeavesTheNextMergeChecked() async {
        let keptA = server.seedLink(digest: digest("a"))
        let parent = server.seedLink(digest: digest("parent"))
        let duplicateA = server.seedLink(digest: digest("a"), main: parent)
        let keptB = server.seedLink(digest: digest("b"))
        let duplicateB = server.seedLink(digest: digest("b"))
        for link in [duplicateB, keptB] { server.personTrash(link) }
        let first = pendingIntent(kept: keptA, duplicate: duplicateA, seed: "a", trashedAt: server.serverTime)
        let second = pendingIntent(kept: keptB, duplicate: duplicateB, seed: "b", trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([first, second]))
        var finder = finder()
        finder.keptReadRetryDelay = .zero

        await finder.resolvePendingMerges()

        XCTAssertEqual(state(of: duplicateB), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [first.key])
    }

    func testAPendingMergeWhoseRestoreIsRefusedLeavesTheNextMergeChecked() async throws {
        let keptA = server.seedLink(digest: digest("a"))
        let duplicateA = server.seedLink(digest: digest("a"))
        let keptB = server.seedLink(digest: digest("b"))
        let duplicateB = server.seedLink(digest: digest("b"))
        indexServer()
        // Both merges trashed their duplicate, and another device trashed both kept photos at the same moment.
        for link in [duplicateA, keptA, duplicateB, keptB] { server.personTrash(link) }
        let first = pendingIntent(kept: keptA, duplicate: duplicateA, seed: "a", trashedAt: server.serverTime)
        let second = pendingIntent(kept: keptB, duplicate: duplicateB, seed: "b", trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([first, second]))
        server.refusedRestores = [duplicateA.nodeID, keptA.nodeID]
        var finder = finder()
        finder.keptReadRetryDelay = .zero

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(state(of: duplicateB), .active, "the second merge restores its duplicate")
        XCTAssertEqual(state(of: keptA), .trashed)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [first.key])
    }

    func testIncompleteEmptyResponseKeepsRecoveryIntentUntilACopyReturns() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        for link in [duplicate, kept] { server.personTrash(link) }
        let intent = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))
        let checker = CopyBoundaryChecker(
            base: server, visibilityRewrite: { _, _ in [:] }, answersIncompletely: true)
        var uncertain = finder(checker: checker)
        uncertain.keptReadRetryDelay = .zero

        await uncertain.resolvePendingMerges()
        XCTAssertEqual(mergeJournal.pendingMerges(), [intent])

        await finder.resolvePendingMerges()
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testFailedMergeVisibilityRequiresCompleteResponsesForTheOwnVolume() async {
        let active = server.seedLink(digest: digest("a"))
        let trashed = server.seedLink(digest: digest("a"))
        server.personTrash(trashed)
        let members = [active, trashed]
        let observed = await finder.activeCopiesAfterFailedMerge(members)
        XCTAssertEqual(observed, [active])

        let checker = CopyBoundaryChecker(
            base: server, visibilityRewrite: { _, _ in [:] }, answersIncompletely: true)
        var uncertain = finder(checker: checker)
        uncertain.keptReadRetryDelay = .zero
        let incomplete = await uncertain.activeCopiesAfterFailedMerge(members)
        XCTAssertNil(incomplete)

        let sameIDInAnotherVolume = PhotoUID(volumeID: "shared", nodeID: active.nodeID)
        let foreign = await finder.activeCopiesAfterFailedMerge([sameIDInAnotherVolume])
        XCTAssertNil(foreign)
    }

    func testKeeperWithoutExplicitMainPhotoStateCannotCompleteRecovery() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        for link in [duplicate, kept] { server.personTrash(link) }
        let intent = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))
        let uncertainStates = [
            RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false),
            RemoteLinkVisibility(isActive: true, mainPhotoLinkID: "other-main"),
        ]
        for state in uncertainStates {
            let checker = CopyBoundaryChecker(
                base: server,
                visibilityRewrite: { _, answer in
                    var visibility = answer
                    visibility[kept.nodeID] = state
                    return visibility
                })
            var uncertain = finder(checker: checker)
            uncertain.keptReadRetryDelay = .zero

            await uncertain.resolvePendingMerges()

            XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [intent.key])
        }
        await finder.resolvePendingMerges()
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    /// The check at the account start and the check at the start of a scan can begin together. The second waits for the
    /// first, so only one of them restores the duplicate of an open merge.
    func testTwoPendingMergeChecksRunOneAfterTheOther() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        // The merge trashed its duplicate, and another device trashed the kept photo at the same moment.
        for link in [duplicate, kept] { server.personTrash(link) }
        XCTAssertTrue(
            mergeJournal.record([
                pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: server.serverTime)
            ]))
        let remote = RestoreGatedRemote(base: server)
        let finder = finder(remote: remote)
        let first = Task { await finder.resolvePendingMerges() }
        await remote.gate.waitForArrival()
        let readsBefore = server.readCounts.visibility

        let second = Task { await finder.resolvePendingMerges() }
        // A second check that does not wait reads the open merge and restores the duplicate again.
        try await waitUntil { finder.pendingChecks.waiting == 1 }
        XCTAssertEqual(server.readCounts.visibility, readsBefore, "the second check waits for the first")
        remote.gate.open()
        await first.value
        await second.value

        XCTAssertEqual(remote.arrivals, 1, "one check restores the duplicate")
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    /// Waits up to five seconds for `condition`, so a missing event fails the test instead of hanging it.
    private func waitUntil(
        _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "the condition did not become true", file: file, line: line)
    }

    func testLateJournalWritesCannotRecreateAPurgedAccountDirectory() throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let intent = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: nil)
        let retained = mergeJournal
        XCTAssertTrue(retained.record([intent]))
        XCTAssertEqual(retained.prepareForWrites(), .ready)
        // A merge can hold this journal across an asynchronous read after prepareForWrites.
        // The production purge removes the whole account root after its stores have closed.
        store = nil
        let purge = BackupLocalDataPurge.purgeAllLocalAccountData(roots: [directory])
        XCTAssertTrue(purge.succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        XCTAssertFalse(retained.record([intent]), "A late record cannot create its missing parent directory")
        XCTAssertTrue(retained.clear([intent]))
        XCTAssertEqual(retained.prepareForWrites(), .unavailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testAJournalThatCannotBeReadStaysAndTakesNoWrite() throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let pending = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: nil)
        XCTAssertTrue(mergeJournal.record([pending]))
        let file = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        let saved = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let other = pendingIntent(kept: duplicate, duplicate: kept, seed: "a", trashedAt: nil)

        XCTAssertEqual(mergeJournal.prepareForWrites(), .unavailable)
        XCTAssertNil(mergeJournal.pendingMerges())
        XCTAssertFalse(mergeJournal.record([other]))
        XCTAssertFalse(mergeJournal.clear([pending]))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), saved, "the pending merge stays in its file")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
                $0.hasPrefix("exact-duplicate-merge-intents-v1.unreadable-")
            }, [], "nothing moved aside")
    }

    func testADeviceClockHoursOffStillRestoresTheLastCopyOfAConcurrentTrash() async throws {
        var pending: [(kept: PhotoUID, intent: ExactDuplicateMergeIntent)] = []
        for (seed, offset) in [("a", -2 * Int64(3600)), ("b", 2 * Int64(3600))] {
            let kept = server.seedLink(digest: digest(seed))
            let duplicate = server.seedLink(digest: digest(seed))
            let intent = pendingIntent(
                kept: kept, duplicate: duplicate, seed: seed, trashedAt: server.serverTime + offset)
            pending.append((kept, intent))
        }
        indexServer()
        // The merges trashed their duplicates, and the person emptied the trash: the server no longer knows them.
        // Another device trashed each kept photo at the moment of the merge, by server time.
        for (_, intent) in pending { server.personTrash(PhotoUID(volumeID: "vol", nodeID: intent.members[0].link)) }
        server.personEmptyTrash()
        for (kept, _) in pending { server.personTrash(kept) }
        XCTAssertTrue(mergeJournal.record(pending.map(\.intent)))

        _ = try await finder.duplicateGroups()

        for (kept, _) in pending {
            XCTAssertEqual(state(of: kept), .active, "the last copy comes back, whichever way the device clock is off")
        }
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), pending.map { $0.intent.key })
    }

    func testAStaleTrashTimeOfADuplicateInTheLibraryDatesNoMerge() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let restoredDuplicate = server.seedLink(digest: digest("a"))
        let purgedDuplicate = server.seedLink(digest: digest("a"))
        indexServer()
        // The person trashed and restored one duplicate long before the merge; its visibility keeps that trash time.
        server.reportsTrashTimeOfRestoredLinks = true
        server.serverTime -= 2 * ExactDuplicateFinder.deviceClockTrashWindow
        server.personTrash(restoredDuplicate)
        server.personRestore(restoredDuplicate)
        server.serverTime += 2 * ExactDuplicateFinder.deviceClockTrashWindow
        // The merge trashed the other duplicate, which left the trash; the trash of the restored one failed. Another
        // device trashed the kept photo at the same moment.
        server.personTrash(purgedDuplicate)
        server.personEmptyTrash()
        server.personTrash(kept)
        let moves = [restoredDuplicate, purgedDuplicate].map {
            UploadRemoteLinkMove(from: $0.nodeID, to: kept.nodeID, contentHash: hash("a"))
        }
        let intent = ExactDuplicateMergeIntent(
            volumeID: "vol", kept: kept.nodeID, contentHash: hash("a"), hashKeyEpoch: epoch,
            members: [
                .init(link: purgedDuplicate.nodeID, moves: [moves[1]]),
                .init(link: restoredDuplicate.nodeID, moves: [moves[0]]),
            ],
            trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))
        // The row of the restored duplicate moved to the kept photo before the trash.
        let source = row("asset-1", names: kept.nodeID, contentHash: hash("a"))

        _ = try await finder.duplicateGroups()

        XCTAssertEqual(store.record(for: source)?.remoteLinkID, kept.nodeID)
        XCTAssertEqual(state(of: restoredDuplicate), .active)
        XCTAssertEqual(mergeJournal.pendingMerges()?.map(\.key), [intent.key])
    }

    /// The restores of the merge.
    private var restores: [String] {
        server.steps.map(\.action).filter { $0.hasPrefix("person restore") }
    }

    func testMergeAllRechecksTheManifestAndCompoundsForEachTrash() async throws {
        for seed in ["a", "b", "c"] {
            _ = server.seedLink(digest: digest(seed))
            let duplicate = server.seedLink(digest: digest(seed))
            row("asset-\(seed)", names: duplicate.nodeID, contentHash: hash(seed))
        }
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        XCTAssertEqual(groups.count, 3)
        let identities = CountingIdentityStore(base: store)
        let finder = finder(identities: identities)
        let readsBefore = server.readCounts

        let results = await finder.merge(requestsFor(groups.map { ($0, $0.members[0]) }))

        XCTAssertEqual(
            results.map { try? $0.get() },
            groups.map { .merged(kept: $0.members[0], trashed: [$0.members[1]], keptDuplicates: [:]) })
        XCTAssertEqual(identities.reads, CountingIdentityStore.Reads(single: 0, batch: 2))
        let reads = server.readCounts
        XCTAssertEqual(reads.favorites - readsBefore.favorites, 1)
        XCTAssertEqual(
            reads.visibility - readsBefore.visibility, 5,
            "one shared check confirms the keepers after the last node read")
        XCTAssertEqual(reads.compound - readsBefore.compound, 7 * groups.count)
        XCTAssertEqual(violations, [])
    }

    /// Three groups whose second member a local source counts as its backup, and the finder for them.
    private func threeGroups() async throws -> (groups: [ExactDuplicateGroup], sources: [UploadSourceIdentity]) {
        var sources: [UploadSourceIdentity] = []
        for seed in ["a", "b", "c"] {
            _ = server.seedLink(digest: digest(seed))
            let duplicate = server.seedLink(digest: digest(seed))
            sources.append(row("asset-\(seed)", names: duplicate.nodeID, contentHash: hash(seed)))
        }
        indexServer()
        let groups = try await finder.duplicateGroups().groups.sorted { $0.contentHash < $1.contentHash }
        XCTAssertEqual(groups.count, 3)
        return (groups, sources)
    }

    private func state(of uid: PhotoUID) -> EditScenarioServer.State? {
        server.links.first { $0.linkID == uid.nodeID }?.state
    }

    /// The backup's duplicate check of this finder, which logs every drop of its cached remote state.
    private func loggingResolver() -> (resolver: SpyIdentityResolver, log: BackupEventLog) {
        let log = BackupEventLog()
        let pipeline = UploadDedupePipeline(store: store, checker: server, replacementJournal: journal)
        return (SpyIdentityResolver(inner: pipeline, log: log), log)
    }

    private func invalidations(in log: BackupEventLog) -> Int {
        log.events.filter { $0 == "manifest.invalidateCachedRemoteState" }.count
    }

    /// The trash requests of the merge, failed ones too.
    private var trashCalls: [String] {
        server.steps.map(\.action).filter { $0.hasPrefix("duplicate trash") || $0 == "failed duplicate trash" }
    }

    func testAMissingKeeperAtDispatchLeavesItsSourceActive() async throws {
        let (groups, _) = try await threeGroups()
        let kept = groups[1].members[0]
        let base = try XCTUnwrap(server)
        let remote = DispatchReadRemote(base: base, member: kept) { base.loseNode(kept) }

        _ = await finder(remote: remote).merge(requestsFor(groups.map { ($0, $0.members[0]) }))

        XCTAssertEqual(state(of: groups[1].members[1]), .active)
        XCTAssertFalse(trashCalls.joined().contains(groups[1].members[1].nodeID))
        XCTAssertEqual(state(of: groups[0].members[1]), .trashed)
        XCTAssertEqual(state(of: groups[2].members[1]), .trashed)
    }

    func testAChangedRankingAtDispatchLeavesOnlyItsOwnGroupUntouched() async throws {
        let (groups, _) = try await threeGroups()
        let first = groups[0].members[1]
        let second = groups[1].members[1]
        let base = try XCTUnwrap(server)
        let remote = DispatchReadRemote(base: base, member: second) {
            base.fileIntoSharedAlbum(second)
        }

        let results = await finder(remote: remote).merge(requestsFor(groups.map { ($0, $0.members[0]) }))

        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual(state(of: groups[2].members[1]), .trashed)
        XCTAssertEqual(state(of: first), .trashed)
        XCTAssertEqual(state(of: second), .active)
        XCTAssertEqual(try results[1].get(), .skipped(.preselectionChanged))
    }

    func testMergeAllTrashesEveryGroupAndDropsTheBackupCacheAfterEachRequest() async throws {
        let (groups, sources) = try await threeGroups()
        let (resolver, log) = loggingResolver()

        let results = await finder(resolver: resolver).merge(requestsFor(groups.map { ($0, $0.members[0]) }))

        XCTAssertEqual(
            results.map { try? $0.get() },
            groups.map { .merged(kept: $0.members[0], trashed: [$0.members[1]], keptDuplicates: [:]) })
        XCTAssertEqual(trashCalls, ["duplicate trash \(groups.map { $0.members[1].nodeID })"])
        XCTAssertEqual(invalidations(in: log), 1)
        for (group, source) in zip(groups, sources) {
            XCTAssertEqual(state(of: group.members[1]), .trashed)
            XCTAssertEqual(store.record(for: source)?.remoteLinkID, group.members[0].nodeID)
        }
        XCTAssertEqual(violations, [])
    }

    func testAFailedTrashFailsOnlyItsGroupAndARetryMovesNoRowTwice() async throws {
        let (groups, sources) = try await threeGroups()
        let (resolver, log) = loggingResolver()
        server.failNextTrash(leaving: groups[0].members[1].nodeID)

        let results = await finder(resolver: resolver).merge(requestsFor(groups.map { ($0, $0.members[0]) }))

        XCTAssertThrowsError(try results[0].get())
        XCTAssertEqual(state(of: groups[0].members[1]), .active)
        for (index, group) in groups.enumerated() {
            XCTAssertEqual(store.record(for: sources[index])?.remoteLinkID, group.members[0].nodeID)
            if index > 0 {
                XCTAssertEqual(
                    try results[index].get(),
                    .merged(kept: group.members[0], trashed: [group.members[1]], keptDuplicates: [:]))
                XCTAssertEqual(state(of: group.members[1]), .trashed)
            }
        }
        XCTAssertEqual(invalidations(in: log), 1)
        let movedRows = sources.map { store.record(for: $0) }
        let first = groups[0]

        let retry = try await finder(resolver: resolver).merge(first, keeping: first.members[0])

        XCTAssertEqual(retry, .merged(kept: first.members[0], trashed: [first.members[1]], keptDuplicates: [:]))
        XCTAssertEqual(sources.map { store.record(for: $0) }, movedRows, "the retry moves no row twice")
        XCTAssertEqual(
            trashCalls,
            ["duplicate trash \(groups.map { $0.members[1].nodeID })"]
                + ["duplicate trash \([first.members[1].nodeID])"])
        XCTAssertEqual(violations, [])
    }

    func testAnIncompleteFirstWindowFinishesBeforeTheFifthGroupStarts() async throws {
        for index in 0..<5 {
            for _ in 0..<2 { _ = server.seedLink(digest: digest("window-\(index)")) }
        }
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        XCTAssertEqual(groups.count, 5)
        let reads = VisibilityReadLog()
        let checker = CopyBoundaryChecker(
            base: server,
            visibilityRewrite: { ids, answer in
                reads.record(ids)
                return reads.calls.count == 1 ? [:] : answer
            })
        let outcomes = await finder(checker: checker).merge(requestsFor(groups.map { ($0, $0.members[0]) }))
        XCTAssertEqual(try outcomes.map { try $0.get() }.count, 5)
        let fifth = Set(try XCTUnwrap(groups.last).members.map(\.nodeID))
        XCTAssertFalse(reads.calls.contains { !fifth.isDisjoint(with: $0) && !fifth.isSuperset(of: $0) })
        XCTAssertEqual(trashCalls.count, 3)
    }

    func testSharedProofSettlesWholeGroupsBeforeReadingTheNextPage() async throws {
        let base = try XCTUnwrap(server)
        let keepers = (0..<4).map { base.seedLink(digest: digest("main-\($0)")) }
        let sources = (0..<4).map { base.seedLink(digest: digest("main-\($0)")) }
        let files = keepers.enumerated().map { index, kept in
            Set((0..<37).map { base.seedLink(digest: digest("\(index)-\($0)"), main: kept).nodeID } + [kept.nodeID])
        }
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        let children = Set(files.joined()).subtracting(keepers.map(\.nodeID))
        let pages = VisibilityReadLog()
        let journal = mergeJournal
        let checker = CopyBoundaryChecker(
            base: base,
            visibilityRead: { ids in
                guard !children.isDisjoint(with: ids) else { return }
                pages.record(ids)
                if pages.calls.count == 2 {
                    let pending = journal.pendingMerges() ?? []
                    XCTAssertEqual(pending.count, 1)
                    if let i = files.firstIndex(where: { !$0.isDisjoint(with: ids) }) { base.personTrash(keepers[i]) }
                }
            })
        _ = await finder(checker: checker).merge(requestsFor(groups.map { ($0, $0.members[0]) }))
        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual(pages.calls.prefix(2).map(\.count), [114, 38])
        let last = try XCTUnwrap(pages.calls.dropFirst().first)
        let changed = try XCTUnwrap(files.firstIndex(where: { !$0.isDisjoint(with: last) }))
        XCTAssertEqual(Set(last), files[changed])
        let pending = try XCTUnwrap(journal.pendingMerges())
        XCTAssertTrue(state(of: sources[changed]) == .active || pending.contains { $0.kept == keepers[changed].nodeID })
        for i in keepers.indices where i != changed {
            XCTAssertEqual(state(of: sources[i]), .trashed)
            XCTAssertFalse(pending.contains { $0.kept == keepers[i].nodeID })
        }
    }

    func testOneChangedKeeperDoesNotClearWithItsNeighbours() async throws {
        for reparent in [false, true] {
            let base = EditScenarioServer()
            server = base
            let keepers = ["x", "y", "z"].map { base.seedLink(digest: digest($0)) }
            let sources = ["x", "y", "z"].map { base.seedLink(digest: digest($0)) }
            let video = base.seedLink(digest: digest("video"), main: keepers[1])
            _ = base.seedLink(digest: digest("video"), main: sources[1])
            indexServer()
            let groups = try await finder.duplicateGroups().groups
            let changed = CopyEvidenceSwitch()
            let remote = LastHolderFactsRemote(base: base, holder: keepers[0], others: [keepers[1], keepers[2], video])
            {
                changed.set()
                if reparent {
                    base.setVisibility(
                        .init(isActive: true, mainPhotoLinkID: sources[1].nodeID, hasExplicitState: true),
                        for: video.nodeID)
                } else {
                    base.personTrash(keepers[1])
                }
            }
            _ = await finder(remote: remote).merge(requestsFor(groups.map { ($0, $0.members[0]) }))
            XCTAssertTrue(changed.isSet)
            XCTAssertEqual(trashCalls.count, 1)
            let pending = try XCTUnwrap(mergeJournal.pendingMerges())
            XCTAssertTrue(state(of: sources[1]) == .active || pending.contains { $0.kept == keepers[1].nodeID })
            for i in [0, 2] {
                XCTAssertEqual(state(of: sources[i]), .trashed)
                XCTAssertFalse(pending.contains { $0.kept == keepers[i].nodeID })
            }
            XCTAssertTrue(mergeJournal.clear(pending))
        }
    }

    func testMergeAllRestoresOnlyTheGroupWhoseKeptPhotoLeftDuringTheTrash() async throws {
        let (groups, sources) = try await threeGroups()
        let (resolver, log) = loggingResolver()
        // Another device keeps the duplicate of the second group and trashes its kept photo meanwhile.
        let remote = try trashThatAlsoMovesTheKeeper(of: groups[1])

        let results = await finder(resolver: resolver, remote: remote).merge(
            requestsFor(groups.map { ($0, $0.members[0]) }))

        checkRestoredMiddleGroup(groups, sources, results)
        XCTAssertEqual(invalidations(in: log), 1 + 1, "after each trash and after the restore")
    }

    func testAFailedTrashOfManyGroupsRestoresOnlyTheGroupWhoseKeptPhotoLeftTheLibrary() async throws {
        let (groups, sources) = try await threeGroups()
        let remote = try trashThatAlsoMovesTheKeeper(of: groups[1], losesReply: true)

        let results = await finder(remote: remote).merge(requestsFor(groups.map { ($0, $0.members[0]) }))

        checkRestoredMiddleGroup(groups, sources, results)
    }

    private func checkRestoredMiddleGroup(
        _ groups: [ExactDuplicateGroup], _ sources: [UploadSourceIdentity],
        _ results: [Result<ExactDuplicateMergeOutcome, any Error>]
    ) {
        XCTAssertEqual(try? results[1].get(), .skipped(.keptLeftLibraryDuringMerge))
        XCTAssertEqual(state(of: groups[1].members[1]), .active, "one copy stays")
        XCTAssertEqual(store.record(for: sources[1])?.remoteLinkID, groups[1].members[1].nodeID, "the row moves back")
        for index in [0, 2] {
            XCTAssertEqual(
                try? results[index].get(),
                .merged(kept: groups[index].members[0], trashed: [groups[index].members[1]], keptDuplicates: [:]))
            XCTAssertEqual(state(of: groups[index].members[0]), .active)
            XCTAssertEqual(state(of: groups[index].members[1]), .trashed)
            XCTAssertEqual(store.record(for: sources[index])?.remoteLinkID, groups[index].members[0].nodeID)
        }
        XCTAssertEqual(restores, ["person restore \(groups[1].members[1].nodeID)"])
        XCTAssertEqual(mergeJournal.pendingMerges(), [], "every group was checked")
        XCTAssertEqual(violations, [])
    }

    func testACancelledTrashOfManyGroupsRestoresTheGroupWhoseKeptPhotoLeftTheLibraryAtTheNextCheck() async throws {
        let (groups, sources) = try await threeGroups()
        let stopping = TrashStoppingRemote(
            base: server, throwsWhenCancelled: true, target: groups[1].members[1],
            removeKeeper: groups[1].members[0])
        let first = finder(remote: stopping)
        let requests = requestsFor(groups.map { ($0, $0.members[0]) })
        let merge = Task { await first.merge(requests) }
        await stopping.gate.waitForArrival()
        // The merge is cancelled while its trash runs, so its answer and every read after it end.
        merge.cancel()
        stopping.gate.open()
        let results = await merge.value
        XCTAssertEqual(
            results.map { (try? $0.get()) != nil }, [false, false, false], "no result was verified before cancellation")
        XCTAssertEqual(restores, [], "no check ran")
        XCTAssertEqual(mergeJournal.pendingMerges()?.count, 3, "all dispatched groups wait for their own check")

        _ = try await finder().duplicateGroups()

        XCTAssertEqual(state(of: groups[1].members[1]), .active, "one copy stays")
        XCTAssertEqual(store.record(for: sources[1])?.remoteLinkID, groups[1].members[1].nodeID, "the row moves back")
        XCTAssertEqual(state(of: groups[0].members[0]), .active)
        XCTAssertEqual(state(of: groups[0].members[1]), .trashed, "the completed trash stands")
        XCTAssertEqual(state(of: groups[2].members[0]), .active)
        XCTAssertEqual(state(of: groups[2].members[1]), .trashed, "the third group was in the same request")
        XCTAssertEqual(trashCalls.count, 1, "recovery never replays the trash")
        XCTAssertEqual(restores, ["person restore \(groups[1].members[1].nodeID)"])
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        XCTAssertEqual(violations, [])
    }

    private func trashThatAlsoMovesTheKeeper(
        of group: ExactDuplicateGroup, losesReply: Bool = false
    ) throws -> some ExactDuplicateRemote {
        let base = try XCTUnwrap(server)
        return BeforeTrashRemote(base: base) { uids in
            guard uids.contains(group.members[1]) else { return }
            base.trashAfterDuplicateTrash = group.members[0].nodeID
            if losesReply { base.applyNextTrashThenFail() }
        }
    }

    /// The check that both apps start when they install an account, on macOS also without a library window.
    @MainActor
    func testTheAccountCheckRestoresAnOpenMergeWithoutDuplicatesAndReadsNothingWithoutOne() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let lifetime = ExactDuplicatesAccountLifetime()
        let readsBefore = server.readCounts

        await lifetime.checkPendingMerges(of: finder)?.value

        XCTAssertEqual(server.readCounts, readsBefore, "no open merge, no read")
        // The app ended between the trash and its check, and another device trashed the kept photo meanwhile.
        server.personTrash(duplicate)
        server.personTrash(kept)
        let intent = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))

        // The next account start checks again; no Duplicates screen or model exists.
        await lifetime.checkPendingMerges(of: finder)?.value

        XCTAssertEqual(state(of: duplicate), .active, "one copy comes back before the person opens Duplicates")
        XCTAssertEqual(restores, ["person restore \(duplicate.nodeID)"])
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        XCTAssertEqual(server.readCounts.favorites, readsBefore.favorites, "no scan and no ranking")
    }

    // MARK: - Empty Recently Deleted

    func testEmptyingTheTrashFirstRestoresAnOpenMergeWhoseKeptPhotoLeftTheLibrary() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        server.personTrash(duplicate)
        let intent = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))
        let reads = server.readCounts
        let question = await RecentlyDeletedEmptying.Prompt.prepare(
            includesProtonTrash: true, checkingMergesWith: finder, accountDataDirectory: directory)
        XCTAssertEqual(question, .failed(.mergeWaits))
        XCTAssertEqual(server.readCounts, reads)
        XCTAssertEqual(mergeJournal.pendingMerges(), [intent])

        // Even a late confirmation from another window must recheck after the kept photo left the library.
        server.personTrash(kept)
        let trash = CountingTrash()
        try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)
        XCTAssertEqual(trash.emptied, 1)
        XCTAssertEqual(state(of: duplicate), .active, "one copy is back before the trash is emptied")
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    @MainActor
    func testEmptyingTheTrashWaitsWhileAnOpenMergeCannotBeChecked() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let intent = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))
        server.configureOptionalReads(visibilityFails: true)
        var finder = finder
        finder.keptReadRetryDelay = .zero

        let confirmed = await finder.confirmNoPendingMerges()

        XCTAssertFalse(confirmed, "the trash can hold the last copy of the group")
        XCTAssertEqual(mergeJournal.pendingMerges(), [intent], "the merge waits for its next check")

        // Connectivity returns after the failed check. Only a refusal can start recovery outside the question.
        server.configureOptionalReads()
        let lifetime = ExactDuplicatesAccountLifetime()
        XCTAssertNil(lifetime.recoverAfterRefusal(.confirm, with: finder))
        XCTAssertNil(lifetime.recoverAfterRefusal(.failed(.journalUnreadable), with: finder))
        let refused = await RecentlyDeletedEmptying.Prompt.prepare(
            includesProtonTrash: true, checkingMergesWith: finder, accountDataDirectory: directory)
        XCTAssertEqual(refused, .failed(.mergeWaits))
        XCTAssertEqual(mergeJournal.pendingMerges(), [intent])
        await lifetime.recoverAfterRefusal(refused, with: finder)?.value
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        let next = await RecentlyDeletedEmptying.Prompt.prepare(
            includesProtonTrash: true, checkingMergesWith: finder, accountDataDirectory: directory)
        XCTAssertEqual(next, .confirm)
    }

    func testEmptyingTheTrashReadsNothingWithoutAnOpenMerge() async {
        _ = server.seedLink(digest: digest("a"))
        let readsBefore = server.readCounts

        let confirmed = await finder.confirmNoPendingMerges()

        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.readCounts, readsBefore, "no open merge, no read")
    }

    func testEmptyingTheTrashWaitsOnceForADamagedMergeJournal() async throws {
        try Data("not a journal".utf8).write(
            to: directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName))

        let confirmed = await finder.confirmNoPendingMerges()

        XCTAssertFalse(confirmed, "the attempt that finds a damaged journal keeps the trash")
    }

    func testTheSharedEmptyStepEmptiesOnlyAfterTheMergeCheck() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let trash = CountingTrash()
        let first = await RecentlyDeletedEmptying.Prompt.prepare(
            includesProtonTrash: true, checkingMergesWith: finder, accountDataDirectory: directory)
        XCTAssertEqual(first, .confirm)
        try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)
        try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: nil, accountDataDirectory: directory)
        XCTAssertEqual(trash.emptied, 2, "without an open merge, and without Duplicates, the trash is emptied")

        let intent = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: server.serverTime)
        XCTAssertTrue(mergeJournal.record([intent]))
        server.configureOptionalReads(visibilityFails: true)
        var finder = finder
        finder.keptReadRetryDelay = .zero
        let blocked = await RecentlyDeletedEmptying.Prompt.prepare(
            includesProtonTrash: true, checkingMergesWith: finder, accountDataDirectory: directory)
        XCTAssertEqual(blocked, .failed(.mergeWaits))
        XCTAssertEqual(mergeJournal.pendingMerges(), [intent])
        do {
            try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)
            XCTFail("an open merge that cannot be checked keeps the trash")
        } catch {
            XCTAssertTrue(error is RecentlyDeletedEmptying.PendingMergeCheck)
        }
        XCTAssertEqual(trash.emptied, 2, "nothing was deleted")
    }

    /// The account's upload stores did not open, so no merger exists. The journal of an earlier session still counts.
    func testTheSharedEmptyStepReadsTheMergeJournalWhenNoMergerExists() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let trash = CountingTrash()
        XCTAssertTrue(mergeJournal.record([pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 100)]))

        await assertKeepsTheTrash(
            try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: nil, accountDataDirectory: directory))
        XCTAssertEqual(trash.emptied, 0, "an open merge keeps the trash")

        XCTAssertTrue(mergeJournal.clear(mergeJournal.pendingMerges() ?? []))
        try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: nil, accountDataDirectory: directory)
        XCTAssertEqual(trash.emptied, 1, "without an open merge the trash is emptied")
    }

    /// A merge that trashed its copies while Recently Deleted is emptied would lose them for good before their check.
    func testAMergeWaitsWhileRecentlyDeletedIsEmptied() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        let finder = finder
        let trash = GatedServerTrash(server: server)
        let emptying = Task { [directory] in
            try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)
        }
        try await waitUntil { trash.arrivals == 1 }

        let merging = Task { try await finder.merge(group, keeping: kept) }
        try await waitUntil { finder.mergeTurns.waiting == 1 }
        XCTAssertEqual(state(of: duplicate), .active, "the merge trashes nothing while the trash is emptied")
        trash.gate.open()
        try await emptying.value
        let outcome = try await merging.value

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(state(of: duplicate), .trashed, "the merged copy stays in Recently Deleted")
        XCTAssertEqual(state(of: kept), .active)
    }

    /// Emptying Recently Deleted waits for a running merge and then empties, instead of failing on its open record.
    func testEmptyingRecentlyDeletedWaitsForARunningMerge() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        let remote = TrashStoppingRemote(base: server)
        let finder = finder(remote: remote)
        let merging = Task { try await finder.merge(group, keeping: kept) }
        // The merge recorded its trash and holds before the check of its kept photo.
        try await waitUntil { state(of: duplicate) == .trashed }
        let trash = CountingTrash()

        let emptying = Task { [directory] in
            try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)
        }
        try await waitUntil { finder.mergeTurns.waiting == 1 }
        XCTAssertEqual(trash.emptied, 0, "the trash is not emptied while the merge runs")
        remote.gate.open()
        let outcome = try await merging.value
        try await emptying.value

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(trash.emptied, 1, "the trash is emptied after the merge checked its kept photo")
    }

    /// An emptying that waits for a merge and is cancelled deletes nothing.
    func testACancelledEmptyingThatWaitsForAMergeDeletesNothing() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        let remote = TrashStoppingRemote(base: server)
        let finder = finder(remote: remote)
        let merging = Task { try await finder.merge(group, keeping: kept) }
        try await waitUntil { state(of: duplicate) == .trashed }
        let trash = CountingTrash()
        let emptying = Task { [directory] in
            try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)
        }
        try await waitUntil { finder.mergeTurns.waiting == 1 }

        emptying.cancel()
        // The cancelled emptying leaves the queue at once; the merge is released only afterwards, so a waiter that
        // stayed would fail the checks below instead of hanging the test.
        try await waitUntil { finder.mergeTurns.waiting == 0 }
        remote.gate.open()
        do {
            try await emptying.value
            XCTFail("a cancelled emptying throws")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        _ = try await merging.value

        XCTAssertEqual(trash.emptied, 0)
        XCTAssertEqual(finder.mergeTurns.waiting, 0)
    }

    #if DEBUG
        /// An emptying whose task is cancelled exactly as the merge hands the turn over deletes nothing.
        func testAnEmptyingCancelledAsTheTurnPassesToItDeletesNothing() async throws {
            let kept = server.seedLink(digest: digest("a"))
            let duplicate = server.seedLink(digest: digest("a"))
            indexServer()
            let group = try await onlyGroup()
            let remote = TrashStoppingRemote(base: server)
            let finder = finder(remote: remote)
            let merging = Task { try await finder.merge(group, keeping: kept) }
            try await waitUntil { state(of: duplicate) == .trashed }
            let trash = CountingTrash()
            let emptying = Task { [directory] in
                try await RecentlyDeletedEmptying.empty(
                    trash, checkingMergesWith: finder, accountDataDirectory: directory)
            }
            try await waitUntil { finder.mergeTurns.waiting == 1 }
            // The merge leaves the queue and hands the turn over; the cancellation lands before the emptying resumes.
            finder.mergeTurns.onHandOverForTesting = { emptying.cancel() }

            remote.gate.open()
            _ = try await merging.value
            do {
                try await emptying.value
                XCTFail("a cancelled emptying throws")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }

            XCTAssertEqual(trash.emptied, 0, "a cancelled emptying deletes nothing")
            XCTAssertEqual(finder.mergeTurns.waiting, 0)
        }
    #endif

    /// A merge that is cancelled while Recently Deleted is emptied trashes nothing.
    func testAMergeCancelledWhileRecentlyDeletedIsEmptiedTrashesNothing() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        let finder = finder
        let trash = GatedServerTrash(server: server)
        let emptying = Task { [directory] in
            try await RecentlyDeletedEmptying.empty(trash, checkingMergesWith: finder, accountDataDirectory: directory)
        }
        try await waitUntil { trash.arrivals == 1 }
        let merging = Task { try await finder.merge(group, keeping: kept) }
        try await waitUntil { finder.mergeTurns.waiting == 1 }

        merging.cancel()
        try await waitUntil { finder.mergeTurns.waiting == 0 }
        trash.gate.open()
        try await emptying.value
        do {
            _ = try await merging.value
            XCTFail("a cancelled merge throws")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(state(of: duplicate), .active, "the cancelled merge trashes nothing")
        XCTAssertEqual(state(of: kept), .active)
    }

    func testADamagedMergeJournalKeepsBlockingEmptyAndStaysInPlace() async throws {
        let trash = CountingTrash()
        let damaged = Data("not a journal".utf8)
        let url = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        try damaged.write(to: url)

        for duplicates: (any ExactDuplicateMerging)? in [finder, nil, finder, nil] {
            await assertKeepsTheTrash(
                try await RecentlyDeletedEmptying.empty(
                    trash, checkingMergesWith: duplicates, accountDataDirectory: directory))
        }

        XCTAssertEqual(trash.emptied, 0)
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    func testAMergeJournalThatCannotBeReadKeepsTheTrashEveryTime() async throws {
        try XCTSkipIf(getuid() == 0, "root reads a file without read permission")
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        XCTAssertTrue(mergeJournal.record([pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 100)]))
        let file = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        let saved = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let trash = CountingTrash()

        for merger in [true, false, true] {
            await assertKeepsTheTrash(
                try await RecentlyDeletedEmptying.empty(
                    trash, checkingMergesWith: merger ? finder : nil, accountDataDirectory: directory))
        }

        XCTAssertEqual(trash.emptied, 0, "a file that cannot be read can hold open merges")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), saved, "the file stays where it is")
    }

    func testUnreadableMergeJournalReportsReasonAndKeepsTrash() async throws {
        try XCTSkipIf(getuid() == 0, "root reads a file without read permission")
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        XCTAssertTrue(mergeJournal.record([pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 100)]))
        let file = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        let saved = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let trash = CountingTrash()
        for merger in [true, false] {
            do {
                try await RecentlyDeletedEmptying.empty(
                    trash, checkingMergesWith: merger ? finder : nil, accountDataDirectory: directory)
                XCTFail("an unreadable journal must block emptying")
            } catch {
                XCTAssertEqual((error as? RecentlyDeletedEmptying.PendingMergeCheck)?.reason, .journalUnreadable)
            }
            XCTAssertEqual(trash.emptied, 0)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), saved)
    }

    private func assertKeepsTheTrash(
        _ expression: @autoclosure () async throws -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await expression()
            XCTFail("no error was thrown", file: file, line: line)
        } catch {
            XCTAssertTrue(error is RecentlyDeletedEmptying.PendingMergeCheck, file: file, line: line)
        }
    }

    @MainActor
    func testTheAccountCheckEndsWithTheAccountButNotWithANewDuplicatesModel() {
        let lifetime = ExactDuplicatesAccountLifetime()
        let check = lifetime.checkPendingMerges(of: finder)
        XCTAssertNotNil(check)

        // The Mac library window builds the Duplicates model of the same account after the account start.
        _ = lifetime.replace(with: finder)
        XCTAssertEqual(check?.isCancelled, false, "a new Duplicates model keeps the account check")

        // A sign-out or a new account ends the check of the earlier account.
        XCTAssertNil(lifetime.checkPendingMerges(of: nil))
        XCTAssertEqual(check?.isCancelled, true)
    }

    /// A check clears only the record that it read: a newer merge of the same group keeps its record for its own check.
    func testAJournalClearKeepsANewerRecordOfTheSameGroup() throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let read = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 100)
        XCTAssertTrue(mergeJournal.record([read]))
        let checked = try XCTUnwrap(mergeJournal.pendingMerges())
        XCTAssertEqual(checked, [read])
        XCTAssertTrue(mergeJournal.clear([read]))

        let newer = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 200)
        XCTAssertTrue(mergeJournal.record([newer]))
        XCTAssertTrue(mergeJournal.clear(checked))

        XCTAssertEqual(mergeJournal.pendingMerges(), [newer], "the newer merge still waits for its check")
        XCTAssertTrue(mergeJournal.clear([newer]))
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testJournalRejectsAnIntentThatOverlapsAPendingMerge() {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let pending = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 100)
        XCTAssertTrue(mergeJournal.record([pending]))
        let next = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 200)
        let swapped = pendingIntent(kept: duplicate, duplicate: kept, seed: "a", trashedAt: 200)

        XCTAssertFalse(mergeJournal.record([next]))
        XCTAssertFalse(mergeJournal.record([swapped]))
        XCTAssertEqual(mergeJournal.pendingMerges(), [pending])
    }

    func testDamagedJournalKeepsBlockingTrashAndPreservesItsBytes() async throws {
        let url = directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName)
        let bytes = Data("not a journal".utf8)
        try bytes.write(to: url)

        let first = await finder.confirmNoPendingMerges()
        let second = await finder.confirmNoPendingMerges()

        XCTAssertFalse(first)
        XCTAssertFalse(second)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    /// Merge All records one trash time for every group of a batch. Clearing one group keeps the other groups' records.
    func testAJournalClearKeepsTheOtherGroupsOfTheSameBatch() throws {
        let keptA = server.seedLink(digest: digest("a"))
        let duplicateA = server.seedLink(digest: digest("a"))
        let keptB = server.seedLink(digest: digest("b"))
        let duplicateB = server.seedLink(digest: digest("b"))
        let first = pendingIntent(kept: keptA, duplicate: duplicateA, seed: "a", trashedAt: 100)
        let second = pendingIntent(kept: keptB, duplicate: duplicateB, seed: "b", trashedAt: 100)
        XCTAssertTrue(mergeJournal.record([first, second]))

        XCTAssertTrue(mergeJournal.clear([first]))

        XCTAssertEqual(mergeJournal.pendingMerges(), [second], "the other group of the batch still waits for its check")
    }

    func testAPendingCheckThatFinishesLateKeepsTheRecordOfANewerMerge() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let read = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 100)
        XCTAssertTrue(mergeJournal.record([read]))
        let gate = FinderGate()
        defer { gate.open() }
        let checker = CopyBoundaryChecker(base: server, beforeVisibility: { await gate.pass() })
        let finder = finder(checker: checker)
        let check = Task { await finder.resolvePendingMerges() }
        await gate.waitForArrival()

        let checking = try XCTUnwrap(mergeJournal.pendingMerges()?.first)
        XCTAssertEqual(checking.key, read.key)
        XCTAssertTrue(mergeJournal.clear([checking]))
        let newer = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: 200)
        XCTAssertTrue(mergeJournal.record([newer]))
        gate.open()
        await check.value

        XCTAssertEqual(mergeJournal.pendingMerges(), [newer], "the late check must not clear the newer merge")
    }

    func testAFailedFavoritesReadWritesNothingForItsGroupAndTheNextGroupReadsAgain() async throws {
        let (groups, sources) = try await threeGroups()
        server.failNextFavoritesRead()

        let requests = requestsFor(groups.map { ($0, $0.members[0]) })
        let run = ExactDuplicateMergeRun(members: groups.flatMap(\.members))
        let advanced = CopyEvidenceSwitch()
        run.beginBatch { if $0.groups > 0 { advanced.set() } }
        var results = await finder.merge([requests[0]], in: run)
        XCTAssertFalse(advanced.isSet, "a read failure before writing can still be deferred")
        results += await finder.merge(Array(requests.dropFirst()), in: run)
        XCTAssertTrue(advanced.isSet)

        XCTAssertEqual(results.map { (try? $0.result.get()) != nil }, [false, true, true])
        XCTAssertEqual(state(of: groups[0].members[1]), .active)
        XCTAssertEqual(
            store.record(for: sources[0])?.remoteLinkID, groups[0].members[1].nodeID, "no row moved")
        XCTAssertEqual(count("mark favorite"), 0)
        XCTAssertEqual(violations, [])
    }

    func testAFailedReadCanOnlyProveNoWriteWhenNoRecoveryRan() async throws {
        for recovery in [false, true] {
            server = EditScenarioServer()
            let kept = server.seedLink(digest: digest("a"))
            let duplicate = server.seedLink(digest: digest("a"))
            indexServer()
            let group = try await onlyGroup()
            if recovery {
                for photo in [kept, duplicate] { server.personTrash(photo) }
                let intent = pendingIntent(kept: kept, duplicate: duplicate, seed: "a", trashedAt: server.serverTime)
                XCTAssertTrue(mergeJournal.record([intent]))
            }
            server.failNextFavoritesRead()
            let run = ExactDuplicateMergeRun(members: group.members)

            let results = await finder.merge(preselected(group, kept), in: run)

            XCTAssertThrowsError(try results[0].result.get())
            XCTAssertEqual(run.networkBeforeWriteFailure(group.id) != nil, !recovery)
            XCTAssertEqual(state(of: duplicate), .active)
        }
    }

    func testMergeDropsTheCachedRemoteStateOfTheBackupSoItNeverAdoptsATrashedDuplicate() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        // The local file has the name of `duplicate`, so the name lookup of the backup finds it.
        let descriptor = UploadResourceDescriptor(
            source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-1"),
            fileURL: URL(fileURLWithPath: "/export/\(duplicate.nodeID)"), filename: duplicate.nodeID, fileSize: 10,
            modificationDate: date(0), precomputedSHA1Digest: digest("a"))
        let pipeline = UploadDedupePipeline(store: store, checker: server, replacementJournal: journal)
        await pipeline.prime([descriptor])

        let outcome = try await finder(resolver: pipeline).merge(try await onlyGroup(), keeping: kept)
        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        let resolved = try await pipeline.resolve(descriptor)
        if resolved.decision == .upload { await pipeline.uploadDidFail(descriptor) }

        XCTAssertNotEqual(resolved.decision, .skip(.activeDuplicate, remoteLinkID: duplicate.nodeID))
        XCTAssertEqual(resolved.decision, .skip(.trashedDuplicate, remoteLinkID: duplicate.nodeID))
        let diagnostic = try XCTUnwrap(store.record(for: descriptor.source))
        XCTAssertEqual(diagnostic.remoteLinkID, duplicate.nodeID)
        XCTAssertFalse(diagnostic.provesUpload, "a retained trash link must never prove active adoption")
    }

    func testMergeKeepsADuplicateWhoseRelatedFileHasNoCopyUnderTheKeptPhoto() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let keptVideo = server.seedLink(digest: digest("video"), main: kept)
        let twin = server.seedLink(digest: digest("a"))
        let twinVideo = server.seedLink(digest: digest("video"), main: twin)
        let different = server.seedLink(digest: digest("a"))
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 1, 1))
        let added = try remote.seed(Data("other video".utf8), under: different, in: directory)
        let addedHash = try XCTUnwrap(server.links.first { $0.linkID == added.nodeID }?.contentHash)
        let videoRow = row("asset-video", names: twinVideo.nodeID, contentHash: hash("video"))
        indexServer()

        let outcome = try await copyingFinder(remote).merge(try await onlyGroup(), keeping: kept)

        // This test deliberately changes meaning: the formerly retained copy can now leave after preserving its file.
        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [twin, different], keptDuplicates: [:]))
        XCTAssertEqual(server.links.first { $0.linkID == different.nodeID }?.state, .trashed)
        let read = try await server.compound(ofMainLink: kept.nodeID)
        let keptCompound = try XCTUnwrap(read)
        XCTAssertTrue(keptCompound.related.contains { $0.contentHash == addedHash && $0.linkID != added.nodeID })
        XCTAssertEqual(keptCompound.related.count, 2)
        XCTAssertEqual(store.record(for: videoRow)?.remoteLinkID, keptVideo.nodeID, "the related row moves to its twin")
        XCTAssertEqual(violations, [])
    }

    func testPreselectionKeepsTheCopyWithTheOriginalAndAdjustmentData() async throws {
        let a = server.seedLink(digest: digest("a"))
        let b = server.seedLink(digest: digest("a"))
        let original = server.seedLink(digest: digest("original"), main: b)
        let adjustment = server.seedLink(digest: digest("adjustment"), main: b)
        let originalRow = row("original", names: original.nodeID, contentHash: hash("original"))
        let adjustmentRow = row("adjustment", names: adjustment.nodeID, contentHash: hash("adjustment"))
        indexServer()
        let reads = server.readCounts.compound

        let results = await finder.merge(try await marked(try await onlyGroup()))

        XCTAssertEqual(try results[0].get(), .merged(kept: b, trashed: [a], keptDuplicates: [:]))
        XCTAssertEqual(state(of: a), .trashed)
        for uid in [b, original, adjustment] { XCTAssertEqual(state(of: uid), .active) }
        XCTAssertEqual(store.record(for: originalRow)?.remoteLinkID, original.nodeID)
        XCTAssertEqual(store.record(for: adjustmentRow)?.remoteLinkID, adjustment.nodeID)
        XCTAssertEqual(server.readCounts.compound - reads, 7, "recovery rereads the holder after both compounds")
        XCTAssertEqual(violations, [])
    }

    func testACopyWithUniqueDetailsStaysWhenItsOriginalCannotBeCopied() async throws {
        let a = server.seedLink(digest: digest("a"))
        let b = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("original"), main: b)
        server.setStoredDetails([orientation], of: a)
        indexServer()
        unavailableBudgets[ObjectIdentifier(server!)] = .init(downloads: 1, uploads: 0)

        let outcome = try await finder.merge(try await onlyGroup(), keeping: a)

        XCTAssertEqual(outcome, .merged(kept: a, trashed: [], keptDuplicates: [b: .copyFailed]))
        XCTAssertEqual(state(of: a), .active)
        XCTAssertEqual(state(of: b), .active)
        XCTAssertEqual(violations, [])
    }

    func testEqualRelatedSetsMergeInBothPreselectionOrders() async throws {
        for keepSecond in [false, true] {
            server = EditScenarioServer()
            let a = server.seedLink(digest: digest("a"))
            let b = server.seedLink(digest: digest("a"))
            _ = server.seedLink(digest: digest("video"), main: a)
            _ = server.seedLink(digest: digest("video"), main: b)
            let kept = keepSecond ? b : a
            let duplicate = keepSecond ? a : b
            server.fileIntoOwnAlbum(kept)
            indexServer()

            let results = await finder.merge(preselected(try await onlyGroup(), kept))

            XCTAssertEqual(try results[0].get(), .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
            XCTAssertEqual(violations, [])
        }
    }

    func testConflictingRelatedFilesKeepBothPreselectedCopies() async throws {
        let a = server.seedLink(digest: digest("a"))
        let b = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("x"), main: a)
        _ = server.seedLink(digest: digest("y"), main: b)
        indexServer()
        unavailableBudgets[ObjectIdentifier(server!)] = .init(downloads: 1, uploads: 0)

        let results = await finder.merge(preselected(try await onlyGroup(), a))

        XCTAssertEqual(
            try results[0].get(), .merged(kept: a, trashed: [], keptDuplicates: [b: .copyFailed]))
        XCTAssertEqual(state(of: a), .active)
        XCTAssertEqual(state(of: b), .active)
        XCTAssertEqual(violations, [])
    }

    func testThreePreselectedCopiesKeepTheCoveringCopyAndMoveRelatedRows() async throws {
        let a = server.seedLink(digest: digest("a"))
        let b = server.seedLink(digest: digest("a"))
        let c = server.seedLink(digest: digest("a"))
        let bVideo = server.seedLink(digest: digest("video"), main: b)
        let cVideo = server.seedLink(digest: digest("video"), main: c)
        let original = server.seedLink(digest: digest("original"), main: c)
        let aRow = row("a", names: a.nodeID, contentHash: hash("a"))
        let bRow = row("b", names: b.nodeID, contentHash: hash("a"))
        let videoRow = row("video", names: bVideo.nodeID, contentHash: hash("video"))
        indexServer()

        let results = await finder.merge(try await marked(try await onlyGroup()))

        XCTAssertEqual(try results[0].get(), .merged(kept: c, trashed: [a, b], keptDuplicates: [:]))
        for source in [aRow, bRow] { XCTAssertEqual(store.record(for: source)?.remoteLinkID, c.nodeID) }
        XCTAssertEqual(store.record(for: videoRow)?.remoteLinkID, cVideo.nodeID)
        for uid in [c, cVideo, original] { XCTAssertEqual(state(of: uid), .active) }
        for uid in [a, b] { XCTAssertEqual(state(of: uid), .trashed) }
        XCTAssertEqual(violations, [])
    }

    func testACoveringCopyCannotSwapInWithoutThePriorKeepersStoredDetails() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let covering = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("video"), main: covering)
        server.setStoredDetails([orientation], of: kept)
        indexServer()
        unavailableBudgets[ObjectIdentifier(server!)] = .init(downloads: 1, uploads: 0)

        let results = await finder.merge(preselected(try await onlyGroup(), kept))

        XCTAssertEqual(try results[0].get(), .merged(kept: kept, trashed: [], keptDuplicates: [covering: .copyFailed]))
        XCTAssertEqual(state(of: kept), .active)
    }

    /// Two uploads of one photo: each has its own time of the last change and its own fraction of the capture second.
    func testTheCopyWithEveryStoredDetailStaysAndGetsTheFilesOfTheOtherCopy() async throws {
        let setup = try copyingScenario()
        let uploadTimes = { (fraction: Int) -> Set<StoredDetail> in
            let time = Data("[\"2024-07-03T09:46:40.\(fraction)Z\"]".utf8)
            return [
                .init(section: "Camera", field: "CaptureTime", value: time),
                .init(section: "iOS.photos", field: "ModificationTime", value: time),
            ]
        }
        for copy in [setup.kept, setup.source] { server.setFingerprint(bare, of: copy) }
        server.setStoredDetails(uploadTimes(100).union([orientation]), of: setup.kept)
        server.setStoredDetails(uploadTimes(900), of: setup.source)
        // The album ranks the copy with the file first.
        server.fileIntoOwnAlbum(setup.source)
        let group = try await onlyGroup()

        let results = await copyingFinder(setup.remote).merge(try await marked(group))

        XCTAssertEqual(
            try results[0].get(), .merged(kept: setup.kept, trashed: [setup.source], keptDuplicates: [:]))
        let kept = try await server.compound(ofMainLink: setup.kept.nodeID)
        XCTAssertEqual(kept?.related.count, 1)
        XCTAssertEqual(violations, [])
    }

    /// No copy has every file, and Proton adds none to the copy in the album. Another copy gets the files, and then
    /// the album.
    func testACopyThatTakesFilesStaysInsteadOfTheCopyInAnAlbum() async throws {
        let setup = try copyingScenario()
        server.setStoredDetails([], of: setup.kept)
        let third = server.seedLink(digest: digest("main"))
        _ = try setup.remote.seed(Data("other original".utf8), under: third, in: directory)
        server.fileIntoOwnAlbum(setup.kept)
        indexServer()

        let results = await copyingFinder(setup.remote).merge(try await marked(try await onlyGroup()))

        guard case .merged(let kept, let trashed, [:]) = try results[0].get() else {
            return XCTFail("the group merges: \(results)")
        }
        XCTAssertTrue([setup.source, third].contains(kept))
        XCTAssertEqual(Set(trashed), Set([setup.kept, setup.source, third]).subtracting([kept]))
        let compound = try await server.compound(ofMainLink: kept.nodeID)
        XCTAssertEqual(compound?.related.count, 2)
        XCTAssertEqual(server.links.first { $0.linkID == kept.nodeID }?.albums.map(\.albumID), ["own-album"])
        XCTAssertEqual(violations, [])

        server = EditScenarioServer()
        let allInAlbums = try copyingScenario(downloads: 0, uploads: 0)
        _ = try allInAlbums.remote.seed(Data("kept original".utf8), under: allInAlbums.kept, in: directory)
        for uid in [allInAlbums.kept, allInAlbums.source] { server.fileIntoOwnAlbum(uid) }
        indexServer()
        let group = try await onlyGroup()
        let none = await copyingFinder(allInAlbums.remote).merge(preselected(group, allInAlbums.kept))
        XCTAssertEqual(
            try none[0].get(),
            .merged(kept: allInAlbums.kept, trashed: [], keptDuplicates: [allInAlbums.source: .albumRefusesFile]))
    }

    func testACoveringCopyCannotSwapInWhenItsStoredDetailsAreUnreadable() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let covering = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("video"), main: covering)
        server.makeDetailsUnreadable(of: covering)
        indexServer()

        let results = await finder.merge(preselected(try await onlyGroup(), kept))

        XCTAssertEqual(try results[0].get(), .merged(kept: kept, trashed: [], keptDuplicates: [covering: .unreadable]))
        XCTAssertEqual(state(of: kept), .active)
    }

    func testCoveringKeepersTieByLinkIDWithoutDeviceDatesAndUseFreshFavoriteTags() async throws {
        for freshFavorite in [false, true] {
            server = EditScenarioServer()
            let a = server.seedLink(digest: digest("a"))
            let b = server.seedLink(digest: digest("a"))
            let c = server.seedLink(digest: digest("a"))
            let remote = TimelineDatesRemote(base: server, unknown: [], stale: [a: date(2), b: date(1), c: date(0)])
            server.fileIntoOwnAlbum(a)
            for uid in [b, c] { _ = server.seedLink(digest: digest("video"), main: uid) }
            // The listing predates this tag, as in a Merge All run cached before another device changed it.
            if freshFavorite { server.setTags([PhotoTag.favorites.rawValue], of: c) }
            indexServer()
            let finder = finder(remote: remote)

            let results = await finder.merge(try await marked(try await onlyGroup(), by: finder))

            XCTAssertEqual(
                try results[0].get(),
                freshFavorite
                    ? .skipped(.preselectionChanged) : .merged(kept: b, trashed: [a, c], keptDuplicates: [:]))
            XCTAssertEqual(violations, [])
        }
    }

    func testAPreselectedCopyInASharedAlbumStaysKeptWhenOnlyACopyOutsideTheAlbumCoversTheRelatedFiles() async throws {
        let inSharedAlbum = server.seedLink(digest: digest("a"))
        let other = server.seedLink(digest: digest("a"))
        server.fileIntoSharedAlbum(inSharedAlbum)
        let remote = CopyingDuplicateRemote(base: server)
        copyRemotes.append((remote, 1, 1))
        _ = try remote.seed(Data("video".utf8), under: other, in: directory)
        indexServer()

        let results = await copyingFinder(remote).merge(preselected(try await onlyGroup(), inSharedAlbum))

        XCTAssertEqual(try results[0].get(), .merged(kept: inSharedAlbum, trashed: [other], keptDuplicates: [:]))
        XCTAssertEqual(state(of: inSharedAlbum), .active)
        XCTAssertEqual(violations, [])
    }

    func testEqualRelatedSetsUseServerOrderEvenWhenThePreselectionCoversEveryone() async throws {
        let c = server.seedLink(digest: digest("a"))
        let b = server.seedLink(digest: digest("a"))
        let k = server.seedLink(digest: digest("a"))
        let remote = TimelineDatesRemote(base: server, unknown: [], stale: [c: date(2), b: date(1), k: date(0)])
        for uid in [c, b, k] { _ = server.seedLink(digest: digest("video"), main: uid) }
        indexServer()
        let group = ExactDuplicateGroup(contentHash: hash("a"), hashKeyEpoch: epoch, members: [k, b, c])

        let finder = finder(remote: remote)
        let results = await finder.merge(try await marked(group, by: finder))

        XCTAssertEqual(try results[0].get(), .merged(kept: c, trashed: [k, b], keptDuplicates: [:]))
        XCTAssertEqual(state(of: c), .active)
        XCTAssertEqual(state(of: k), .trashed)
        XCTAssertEqual(state(of: b), .trashed)
        XCTAssertEqual(violations, [])
    }

    func testASharedKeeperMergesANonsharedPoorerCopyWithoutSwapping() async throws {
        let poorer = server.seedLink(digest: digest("a"))
        let kept = server.seedLink(digest: digest("a"))
        server.share(kept)
        let original = server.seedLink(digest: digest("original"), main: kept)
        indexServer()

        let results = await finder.merge(preselected(try await onlyGroup(), kept))

        XCTAssertEqual(try results[0].get(), .merged(kept: kept, trashed: [poorer], keptDuplicates: [:]))
        XCTAssertEqual(state(of: kept), .active)
        XCTAssertEqual(state(of: original), .active)
        XCTAssertEqual(state(of: poorer), .trashed)
        XCTAssertEqual(violations, [])
    }

    func testASharedKeeperNeverSwapsEvenWhenAnotherSharedMemberIsUnreadable() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let richer = server.seedLink(digest: digest("a"))
        let shared = server.seedLink(digest: digest("a"))
        server.share(kept)
        server.share(shared)
        let video = server.seedLink(digest: digest("video"), main: richer)
        let unreadable = server.seedLink(digest: digest("original"), main: shared)
        server.personTrash(unreadable)
        indexServer()

        let results = await finder.merge(preselected(try await onlyGroup(), kept))

        XCTAssertEqual(
            try results[0].get(),
            .merged(kept: kept, trashed: [], keptDuplicates: [richer: .relatedFileWithoutTwin, shared: .shared]))
        for uid in [kept, richer, shared, video] { XCTAssertEqual(state(of: uid), .active) }
        XCTAssertEqual(violations, [])
    }

    func testASharedPoorerPreselectionNeverSwapsOrTrashes() async throws {
        let a = server.seedLink(digest: digest("a"))
        let b = server.seedLink(digest: digest("a"))
        server.share(a)
        server.share(b)
        _ = server.seedLink(digest: digest("original"), main: b)
        indexServer()

        let results = await finder.merge(preselected(try await onlyGroup(), a))

        XCTAssertEqual(try results[0].get(), .merged(kept: a, trashed: [], keptDuplicates: [b: .shared]))
        XCTAssertEqual(state(of: a), .active)
        XCTAssertEqual(state(of: b), .active)
        XCTAssertEqual(violations, [])
    }

    func testSwappedKeeperReceivesFavoriteAlbumCoverAndFailedTrashIntent() async throws {
        let a = server.seedLink(digest: digest("a"))
        let b = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("original"), main: b)
        server.decorate(a, inSharedAlbum: false)
        server.setAlbumCover("own-album", to: a)
        let source = row("a", names: a.nodeID, contentHash: hash("a"))
        indexServer()
        server.applyNextTrashThenFail()
        // Keep the intent open after the failed trash, as when its confirmation cannot be read.
        server.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts

        let results = await finder.merge(try await marked(try await onlyGroup()))

        XCTAssertThrowsError(try results[0].get())
        let keptLink = try XCTUnwrap(server.links.first { $0.linkID == b.nodeID })
        XCTAssertTrue(keptLink.favorite)
        XCTAssertEqual(keptLink.albums, [.init(volumeID: "vol", albumID: "own-album")])
        XCTAssertEqual(server.albumCovers, ["own-album": b.nodeID])
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, b.nodeID)
        XCTAssertEqual(mergeJournal.pendingMerges()?.first?.kept, b.nodeID)
        XCTAssertEqual(violations, [])
    }

    func testOtherMetadataNeverBecomeTheCoveringKeeper() async throws {
        let a = server.seedLink(digest: digest("a"))
        let b = server.seedLink(digest: digest("a"))
        let c = server.seedLink(digest: digest("a"))
        for uid in [b, c] { _ = server.seedLink(digest: digest("video"), main: uid) }
        _ = server.seedLink(digest: digest("original"), main: b)
        server.setFingerprint(.init(pixelWidth: 42), of: b)
        indexServer()

        let results = await finder.merge(preselected(try await onlyGroup(), c))

        XCTAssertEqual(try results[0].get(), .merged(kept: c, trashed: [a], keptDuplicates: [b: .differentDetails]))
        XCTAssertEqual(state(of: b), .active)
        XCTAssertEqual(violations, [])
    }

    func testAnUnreadableCopyKeepsTheWholeGroup() async throws {
        for excludedMember in [false, true] {
            server = EditScenarioServer()
            let a = server.seedLink(digest: digest("a"))
            let b = server.seedLink(digest: digest("a"))
            let c = server.seedLink(digest: digest("a"))
            _ = server.seedLink(digest: digest("video"), main: b)
            let unreadableFile = server.seedLink(digest: digest("original"), main: c)
            server.personTrash(unreadableFile)
            if excludedMember {
                server.setFingerprint(.init(pixelWidth: 42), of: c)
            }
            indexServer()

            let results = await finder.merge(try await marked(try await onlyGroup()))

            XCTAssertEqual(
                try results[0].get(),
                .merged(
                    kept: b, trashed: [],
                    keptDuplicates: [a: .keptWithItsGroup, c: .unreadable]))
            for uid in [a, b, c] { XCTAssertEqual(state(of: uid), .active) }
            XCTAssertEqual(violations, [])
        }
    }

    func testEditRecordedDuringSuccessorLookupKeepsTheDuplicate() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let owner = row("duplicate", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let group = try await onlyGroup()
        let gate = FinderGate()
        defer { gate.open() }
        let checker = CopyBoundaryChecker(base: server, beforeSuccessors: { await gate.pass() })
        let finder = finder(checker: checker)
        let merge = Task { try await finder.merge(group, keeping: kept) }
        await gate.waitForArrival()
        let edit = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "edit")
        try journal.addSuperseded(duplicate, for: edit)
        gate.open()
        _ = try await merge.value

        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(store.record(for: owner)?.remoteLinkID, duplicate.nodeID)
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testEditRecordedAsTheMergeIntentIsWrittenPreventsRebindAndTrash() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let owner = row("duplicate", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let replacementJournal = try XCTUnwrap(journal)
        let edit = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "edit")
        let mergeJournal = CopyStoppingJournal(base: mergeJournal) {
            try? replacementJournal.addSuperseded(duplicate, for: edit)
        }
        let group = try await onlyGroup()

        let results = await finder(mergeJournal: mergeJournal).merge(requestsFor([(group, kept)]))

        XCTAssertThrowsError(try results[0].get())
        XCTAssertTrue(replacementJournal.namesAnyLink([duplicate.nodeID]))
        XCTAssertEqual(store.record(for: owner)?.remoteLinkID, duplicate.nodeID)
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testUploadProofLostDuringSuccessorLookupKeepsTheDuplicate() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let owner = row("duplicate", names: duplicate.nodeID, contentHash: hash("a"))
        var unproven = try XCTUnwrap(store.record(for: owner))
        unproven.outcome = nil
        indexServer()
        let group = try await onlyGroup()
        let gate = FinderGate()
        defer { gate.open() }
        let checker = CopyBoundaryChecker(base: server, beforeSuccessors: { await gate.pass() })
        let finder = finder(checker: checker)
        let merge = Task { try await finder.merge(group, keeping: kept) }
        await gate.waitForArrival()
        XCTAssertTrue(store.upsert(unproven))
        gate.open()
        _ = try await merge.value

        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(store.record(for: owner)?.remoteLinkID, duplicate.nodeID)
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testTheManifestTransactionRejectsARowThatLeftTheVerifiedSource() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let owner = row("duplicate", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let identities = CountingIdentityStore(base: store)
        let manifest = try XCTUnwrap(store)
        identities.beforeVerifiedRebind = {
            guard var current = manifest.record(for: owner) else { return }
            current.remoteLinkID = "other"
            _ = manifest.upsert(current)
        }
        let group = try await onlyGroup()

        do {
            _ = try await finder(identities: identities).merge(group, keeping: kept)
            XCTFail("The owner moved before the transaction could verify it")
        } catch {
            XCTAssertEqual(error as? UploadError, .internalFailure(.identityManifestNotUpdated))
        }

        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertTrue(trashCalls.isEmpty)
        XCTAssertEqual(manifest.record(for: owner)?.remoteLinkID, "other")
    }

    func testTheManifestTransactionRejectsANewOwnerWithoutUploadProof() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let owner = row("duplicate", names: duplicate.nodeID, contentHash: hash("a"))
        let peer = server.seedLink(digest: digest("b"))
        let safeSource = server.seedLink(digest: digest("b"))
        indexServer()
        let identities = CountingIdentityStore(base: store)
        let manifest = try XCTUnwrap(store)
        let proven = try XCTUnwrap(manifest.record(for: owner))
        let newSource = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "new")
        var unproven = proven
        unproven.source = newSource
        unproven.outcome = nil
        identities.beforeVerifiedRebind = { [unproven] in _ = manifest.upsert(unproven) }
        let groups = try await finder.duplicateGroups().groups
        let first = try XCTUnwrap(groups.first { $0.members.contains(kept) })
        let second = try XCTUnwrap(groups.first { $0.members.contains(peer) })
        let results = await finder(identities: identities).merge(preselected(first, kept) + preselected(second, peer))

        XCTAssertThrowsError(try results[0].get())
        XCTAssertEqual(store.record(for: owner)?.remoteLinkID, duplicate.nodeID)
        XCTAssertEqual(store.record(for: newSource)?.remoteLinkID, duplicate.nodeID)
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(try results[1].get(), .merged(kept: peer, trashed: [safeSource], keptDuplicates: [:]))
        XCTAssertEqual(state(of: safeSource), .trashed)
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    func testMergeKeepsADuplicateThatAPendingEditReplacementNames() async throws {
        let kept = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("video"), main: kept)
        let superseded = server.seedLink(digest: digest("a"))
        let retiring = server.seedLink(digest: digest("a"))
        let retiringVideo = server.seedLink(digest: digest("video"), main: retiring)
        let free = server.seedLink(digest: digest("a"))
        let asset = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-edit")
        try journal.addSuperseded(superseded, for: asset)
        try journal.seedRetireIntent(["link-9999": [retiringVideo.nodeID]], for: asset)
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(
            outcome,
            .merged(
                kept: kept, trashed: [free],
                keptDuplicates: [superseded: .pendingEditReplacement, retiring: .pendingEditReplacement]))
        XCTAssertEqual(server.links.first { $0.linkID == superseded.nodeID }?.state, .active)
        XCTAssertEqual(server.links.first { $0.linkID == retiring.nodeID }?.state, .active)
        XCTAssertEqual(violations, [])
    }

    func testMergeDoesNotTreatATrashedOutcomeAsProofAfterTheOwnerSnapshot() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let identities = CountingIdentityStore(base: store)
        let manifest = try XCTUnwrap(store)
        identities.afterOwnerSnapshot = {
            guard var record = manifest.record(for: source) else { return }
            record.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
            _ = manifest.upsert(record)
        }

        let outcome = try await finder(identities: identities).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(
            outcome, .merged(kept: kept, trashed: [], keptDuplicates: [duplicate: .neededByLocalSource]))
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(manifest.record(for: source)?.remoteLinkID, duplicate.nodeID)
        XCTAssertEqual(manifest.record(for: source)?.outcome, "duplicateTrashed")
    }

    func testMergeKeepsADuplicateWhoseRowMovesToAnotherLinkAfterTheOwnerSnapshot() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        let source = row("asset", names: duplicate.nodeID, contentHash: hash("a"))
        indexServer()
        let identities = CountingIdentityStore(base: store)
        let manifest = try XCTUnwrap(store)
        identities.afterOwnerSnapshot = {
            guard var record = manifest.record(for: source) else { return }
            record.remoteLinkID = "link-elsewhere"
            _ = manifest.upsert(record)
        }

        let outcome = try await finder(identities: identities).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(
            outcome, .merged(kept: kept, trashed: [], keptDuplicates: [duplicate: .neededByLocalSource]))
        XCTAssertEqual(state(of: duplicate), .active)
    }

    func testMergeKeepsEveryDuplicateWhenTheStoreCannotTellItsOwners() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        indexServer()
        let identities = CountingIdentityStore(base: store)
        identities.ownersUnknown = true

        let outcome = try await finder(identities: identities).merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(
            outcome, .merged(kept: kept, trashed: [], keptDuplicates: [duplicate: .neededByLocalSource]))
        XCTAssertEqual(state(of: duplicate), .active)
    }

    func testMergeKeepsADuplicateThatALocalSourceNeedsWhenItsRowCannotMove() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let earlierKey = server.seedLink(digest: digest("a"))
        let otherBytes = server.seedLink(digest: digest("a"))
        let movable = server.seedLink(digest: digest("a"))
        let earlierRow = row("asset-1", names: earlierKey.nodeID, contentHash: hash("a"), epoch: "earlier-epoch")
        let otherRow = row("asset-2", names: otherBytes.nodeID, contentHash: hash("b"))
        let movableRow = row("asset-3", names: movable.nodeID, contentHash: hash("a"))
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)

        XCTAssertEqual(
            outcome,
            .merged(
                kept: kept, trashed: [movable],
                keptDuplicates: [earlierKey: .neededByLocalSource, otherBytes: .neededByLocalSource]))
        XCTAssertEqual(store.record(for: earlierRow)?.remoteLinkID, earlierKey.nodeID)
        XCTAssertEqual(store.record(for: otherRow)?.remoteLinkID, otherBytes.nodeID)
        XCTAssertEqual(store.record(for: movableRow)?.remoteLinkID, kept.nodeID)
    }

    func testMergeMovesTheManifestRowSoTheNextBackupSkipsWithoutAnUpload() async throws {
        let descriptor = UploadResourceDescriptor(
            source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-1"),
            fileURL: URL(fileURLWithPath: "/export/IMG_1.JPG"), filename: "IMG_1.JPG", fileSize: 10,
            modificationDate: date(0), precomputedSHA1Digest: digest("a"))
        let pipeline = UploadDedupePipeline(store: store, checker: server, replacementJournal: journal)
        let first = try await pipeline.resolve(descriptor)
        XCTAssertEqual(first.decision, .upload)
        let kept = server.seedLink(digest: digest("a"))
        let ownUpload = server.seedLink(digest: digest("a"))
        try await pipeline.recordUploaded(
            descriptor, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: ownUpload.nodeID)
        indexServer()

        let outcome = try await finder.merge(try await onlyGroup(), keeping: kept)
        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [ownUpload], keptDuplicates: [:]))
        let moved = try XCTUnwrap(store.record(for: descriptor.source))
        XCTAssertEqual(moved.remoteLinkID, kept.nodeID)
        XCTAssertEqual(moved.outcome, UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)

        let stepsBefore = server.steps.count
        let next = UploadDedupePipeline(store: store, checker: server, replacementJournal: journal)
        let again = try await next.resolve(descriptor)

        XCTAssertEqual(again.decision, .skip(.knownFromManifest, remoteLinkID: kept.nodeID))
        XCTAssertEqual(server.steps.count, stepsBefore, "the next backup neither uploads nor trashes")
    }

    func testRebindMovesOnlyCurrentRowsAndRepeatsNothing() throws {
        let current = row("asset-1", names: "link-dup", contentHash: hash("a"))
        let earlierKey = row("asset-2", names: "link-dup", contentHash: hash("a"), epoch: "earlier-epoch")
        let otherBytes = row("asset-3", names: "link-dup", contentHash: hash("b"))
        let move = UploadRemoteLinkMove(from: "link-dup", to: "link-kept", contentHash: hash("a"))

        XCTAssertTrue(store.rebindRemoteLinks([move], hashKeyEpoch: epoch))
        let moved = try XCTUnwrap(store.record(for: current))
        XCTAssertTrue(store.rebindRemoteLinks([move], hashKeyEpoch: epoch))

        XCTAssertEqual(moved.remoteLinkID, "link-kept")
        XCTAssertEqual(store.record(for: current), moved, "a repeated move writes nothing")
        XCTAssertEqual(store.record(for: earlierKey)?.remoteLinkID, "link-dup")
        XCTAssertEqual(store.record(for: otherBytes)?.remoteLinkID, "link-dup")
    }

    /// Three duplicates whose details cannot be read, under a kept photo and a counting checker (#794).
    private func unreadableGroup(
        _ tag: String
    ) async throws -> (group: ExactDuplicateGroup, kept: PhotoUID, unreadable: [PhotoUID], reads: VisibilityReadLog) {
        let kept = server.seedLink(digest: digest(tag))
        server.setFavorite(true, of: kept)
        let unreadable = (0..<3).map { _ in server.seedLink(digest: digest(tag)) }
        indexServer()
        return (try await onlyGroup(), kept, unreadable, VisibilityReadLog())
    }

    private func unreadableChecker(_ unreadable: [PhotoUID], reads: VisibilityReadLog) -> CopyBoundaryChecker {
        let unreadableLinks = Set(unreadable.map(\.nodeID))
        var checker = CopyBoundaryChecker(base: server)
        checker.compoundRewrite = { linkID, read in unreadableLinks.contains(linkID) ? nil : read }
        checker.visibilityRead = { reads.record($0) }
        return checker
    }

    private func groupReads(_ reads: VisibilityReadLog, of group: ExactDuplicateGroup) -> Int {
        reads.calls.filter { Set($0) == Set(group.members.map(\.nodeID)) }.count
    }

    /// The scan accepts an incomplete state answer and shows the copies that it names, as before #553. Only the
    /// duplicate check of the backup requires a complete answer.
    func testAnIncompleteStateAnswerShowsTheCopiesThatItNames() async throws {
        let copies = (0..<3).map { _ in server.seedLink(digest: digest("incomplete-scan")) }
        indexServer()
        var checker = CopyBoundaryChecker(base: server)
        checker.answersIncompletely = true
        checker.visibilityRewrite = { _, answer in answer.filter { $0.key != copies[2].nodeID } }

        do {
            let groups = try await finder(checker: checker).duplicateGroups().groups
            XCTAssertEqual(groups.map { Set($0.members) }, [Set(copies.prefix(2))])
        } catch {
            XCTFail("An incomplete state answer must not fail the scan: \(error)")
        }
    }

    func testAnIncompleteStateAnswerRefusesTheSubmittedGroup() async throws {
        let kept = server.seedLink(digest: digest("incomplete-plan"))
        let copy = server.seedLink(digest: digest("incomplete-plan"))
        indexServer()
        let group = try await onlyGroup()
        var checker = CopyBoundaryChecker(base: server)
        checker.answersIncompletely = true
        checker.visibilityRewrite = { _, answer in answer.filter { $0.key != copy.nodeID } }

        do {
            let outcome = try await finder(checker: checker).merge(group, keeping: kept)
            XCTAssertEqual(outcome, ExactDuplicateMergeOutcome.skipped(.groupChanged))
        } catch {
            XCTFail("An incomplete state answer must refuse the group: \(error)")
        }
        XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash ") })
    }

    /// Documented limit: a removal after a complete reconciliation answer is not seen by the same plan. The merge
    /// keeps the three copies as unreadable and trashes nothing; the next load shows the removal.
    func testARemovalAfterACompleteAnswerIsSeenOnlyByTheNextPlan() async throws {
        let (group, kept, unreadable, reads) = try await unreadableGroup("late-removal")
        let base = try XCTUnwrap(server)
        var checker = unreadableChecker(unreadable, reads: reads)
        let groupLinks = Set(group.members.map(\.nodeID))
        checker.visibilityRewrite = { linkIDs, answer in
            if Set(linkIDs) == groupLinks, reads.calls.filter({ Set($0) == groupLinks }).count == 2 {
                for link in unreadable { base.personTrash(link) }
            }
            return answer
        }

        let outcome = try await finder(checker: checker).merge(group, keeping: kept)

        XCTAssertEqual(
            outcome,
            ExactDuplicateMergeOutcome.merged(
                kept: kept, trashed: [],
                keptDuplicates: Dictionary(uniqueKeysWithValues: unreadable.map { ($0, .unreadable) })))
        XCTAssertEqual(groupReads(reads, of: group), 2)
        XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash ") })
    }

    /// A removal before the first reconciliation read still ends the plan.
    func testARemovalBeforeTheFirstReconciliationReadEndsThePlan() async throws {
        let (group, kept, unreadable, reads) = try await unreadableGroup("left")
        let base = try XCTUnwrap(server)
        let unreadableLinks = Set(unreadable.map(\.nodeID))
        var checker = unreadableChecker(unreadable, reads: reads)
        checker.compoundRewrite = { linkID, read in
            guard unreadableLinks.contains(linkID) else { return read }
            for link in unreadable { base.personTrash(link) }
            return nil
        }

        let outcome = try await finder(checker: checker).merge(group, keeping: kept)

        XCTAssertEqual(outcome, ExactDuplicateMergeOutcome.skipped(.noDuplicateLeft))
        XCTAssertEqual(groupReads(reads, of: group), 2)
    }

    /// Every group of one merge batch reads its own link states at its own first unreadable member.
    func testEachGroupOfABatchReadsItsOwnLinkStates() async throws {
        var groups: [(kept: PhotoUID, unreadable: [PhotoUID])] = []
        for tag in ["first", "second"] {
            let kept = server.seedLink(digest: digest(tag))
            server.setFavorite(true, of: kept)
            groups.append((kept, (0..<3).map { _ in server.seedLink(digest: digest(tag)) }))
        }
        indexServer()
        let scanned = try await finder.duplicateGroups().groups
        XCTAssertEqual(scanned.count, 2)
        let reads = VisibilityReadLog()
        let checker = unreadableChecker(groups.flatMap(\.unreadable), reads: reads)
        let requests = try groups.map { entry in
            let group = try XCTUnwrap(scanned.first { $0.members.contains(entry.kept) })
            return ExactDuplicateMergeRequest(group: group, kept: entry.kept)
        }

        let outcomes = await finder(checker: checker).merge(requests)

        XCTAssertEqual(outcomes.count, groups.count)
        for (index, entry) in groups.enumerated() {
            XCTAssertEqual(groupReads(reads, of: requests[index].group), 2)
            XCTAssertEqual(
                try outcomes[index].get(),
                ExactDuplicateMergeOutcome.merged(
                    kept: entry.kept, trashed: [],
                    keptDuplicates: Dictionary(uniqueKeysWithValues: entry.unreadable.map { ($0, .unreadable) })))
        }
    }

    func testARetryAfterAFailedTrashRepeatsNoWriteAndLosesNothing() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        server.decorate(duplicate, inSharedAlbum: false)
        let source = row("asset-1", names: duplicate.nodeID, contentHash: hash("a"))
        server.share(kept)
        indexServer()
        let group = try await onlyGroup()

        server.failNextTrash()
        do {
            _ = try await finder.merge(group, keeping: kept)
            XCTFail("The failed trash must surface")
        } catch {}
        XCTAssertEqual(server.links.first { $0.linkID == duplicate.nodeID }?.state, .active)
        XCTAssertEqual(store.record(for: source)?.remoteLinkID, kept.nodeID)
        let movedRow = store.record(for: source)

        let retry = try await finder.merge(group, keeping: kept)
        XCTAssertEqual(retry, .merged(kept: kept, trashed: [duplicate], keptDuplicates: [:]))
        XCTAssertEqual(count("mark favorite"), 1)
        XCTAssertEqual(
            server.links.first { $0.linkID == kept.nodeID }?.albums, [.init(volumeID: "vol", albumID: "own-album")],
            "the repeated album add keeps one membership")
        XCTAssertEqual(store.record(for: source), movedRow, "the retry moves no row twice")

        // A crash after the trash leaves no duplicate to merge.
        let stepsBefore = server.steps.count
        let afterTrash = try await finder.merge(group, keeping: kept)
        XCTAssertEqual(afterTrash, .skipped(.noDuplicateLeft))
        XCTAssertEqual(server.steps.count, stepsBefore)
        XCTAssertEqual(violations, [])
    }

    /// The trash of the first try moved the duplicate, but its answer and every check afterwards failed, as when the
    /// system suspends the app during the request. The source can return before the app resumes.
    @MainActor
    func testMergeAllKeepsARestoredSourceAfterAnAmbiguousTrash() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        for uid in [kept, duplicate] { server.setFingerprint(described, of: uid) }
        indexServer()
        let gate = FinderGate()
        defer { gate.open() }
        var finder = finder(remote: BeforeTrashRemote(base: server) { _ in await gate.pass() })
        finder.keptReadRetryDelay = .zero
        let model = ExactDuplicatesModel(finder: finder)
        await model.load(checkAllGroups: true)
        server.applyNextTrashThenFail()
        server.failingVisibilityReadsAfterDuplicateTrash = ExactDuplicateFinder.keptReadAttempts

        let merge = Task { await model.mergeAll() }
        await gate.waitForArrival()
        model.pauseMerging()
        gate.open()
        await model.runningMergeWorkEnded()
        XCTAssertEqual(state(of: duplicate), .trashed, "the first try moved the duplicate")
        server.personRestore(duplicate)
        model.resumeMerging()
        await merge.value

        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual(state(of: duplicate), .active)
        XCTAssertEqual(state(of: kept), .active)
        XCTAssertGreaterThan(model.counts.failed, 0)
        XCTAssertEqual(violations, [])
    }

    // MARK: - Metadata

    private var described: ExactDuplicateFingerprint {
        ExactDuplicateFingerprint(
            captureTime: Date(timeIntervalSince1970: 1_720_000_000), latitude: 10.5, longitude: -20.25,
            device: "Test Camera", pixelWidth: 4000, pixelHeight: 3000, mimeType: "image/heic")
    }

    /// An upload that carries only the capture time and the type, without location, camera, and dimensions.
    private var bare: ExactDuplicateFingerprint {
        ExactDuplicateFingerprint(captureTime: Date(timeIntervalSince1970: 1_720_000_000), mimeType: "image/heic")
    }

    @MainActor
    func testThreeCopiesWhereOneLacksMetadataKeepTheRichestCopy() async throws {
        let poorer = server.seedLink(digest: digest("a"))
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        server.setFingerprint(bare, of: poorer)
        server.setFingerprint(described, of: first)
        server.setFingerprint(described, of: second)
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        let fallback = await finder.fallbackMembers(of: groups)
        XCTAssertEqual(fallback.values.first?.first, poorer, "before the ranking the poorer copy is checked")
        let model = ExactDuplicatesModel(finder: finder)

        await model.load()

        XCTAssertEqual(model.groups.count, 1)
        let group = try XCTUnwrap(model.groups.first)
        XCTAssertEqual(Set(group.members), [first, second], "the exact part excludes the poorer copy")
        XCTAssertNotEqual(group.kept, poorer)
        XCTAssertEqual(group.scanGroup.fingerprint, described)
        XCTAssertEqual(model.copyCount, 2)

        await model.mergeAll()

        XCTAssertEqual(
            server.links.first { $0.linkID == poorer.nodeID }?.state, .trashed, "the keeper has every detail")
        let active = [first, second].filter { uid in server.links.first { $0.linkID == uid.nodeID }?.state == .active }
        XCTAssertEqual(active, [group.kept], "one of the two equal copies moves to Recently Deleted")
        XCTAssertEqual(violations, [])
    }

    func testAMergeLeavesACopyWhoseMetadataDifferFromTheKeptPhoto() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let equal = server.seedLink(digest: digest("a"))
        let changed = server.seedLink(digest: digest("a"))
        for uid in [kept, equal, changed] { server.setFingerprint(described, of: uid) }
        indexServer()
        let group = try await onlyGroup()
        // The metadata of one copy changed after the screen read them.
        server.setFingerprint(bare, of: changed)

        let outcome = try await finder.merge(group, keeping: kept)

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [equal], keptDuplicates: [changed: .differentDetails]))
        XCTAssertEqual(server.links.first { $0.linkID == changed.nodeID }?.state, .active)
        XCTAssertEqual(violations, [])
    }

    func testTheKeptCarriesEveryRuleMovesACopyWithFewerDetailsWhateverItsNameAndCarriesItsFavoriteAndAlbums()
        async throws
    {
        let kept = server.seedLink(digest: digest("a"))
        let poorer = server.seedLink(digest: digest("a"))
        server.setFingerprint(described, of: kept)
        server.setFingerprint(bare, of: poorer)
        // The file name and the file's modification time are no details: the copies differ in both.
        server.setModificationDate(date(1), of: kept)
        server.setModificationDate(date(2), of: poorer)
        server.setStoredDetails([orientation], of: kept)
        let poorerName = try XCTUnwrap(server.links.first { $0.linkID == poorer.nodeID }?.nameHash)
        XCTAssertNotEqual(server.links.first { $0.linkID == kept.nodeID }?.nameHash, poorerName)
        try await server.markFavorite([poorer])
        server.fileIntoOwnAlbum(poorer)
        indexServer()
        let group = try await onlyGroup()

        let equal = try await finder.merge(group, keeping: kept)
        XCTAssertEqual(
            equal, .skipped(.preselectionChanged),
            "the Duplicates merge never moves a copy with other metadata")
        let request = ExactDuplicateMergeRequest(
            group: ExactDuplicateGroup(
                contentHash: group.contentHash, hashKeyEpoch: group.hashKeyEpoch, members: group.members,
                fingerprint: described),
            suggestedKept: kept)
        XCTAssertEqual(request.details, .keptCarriesEvery)
        let outcome = try await finder.merge([request])[0].get()

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [poorer], keptDuplicates: [:]))
        XCTAssertEqual(
            server.links.first { $0.linkID == poorer.nodeID }?.nameHash, poorerName,
            "the moved copy keeps its name in Recently Deleted")
        let keptLink = try XCTUnwrap(server.links.first { $0.linkID == kept.nodeID })
        XCTAssertTrue(keptLink.favorite, "the favorite of the trashed copy moves to the kept copy")
        XCTAssertTrue(keptLink.albums.contains(.init(volumeID: "vol", albumID: "own-album")))
        XCTAssertEqual(server.links.first { $0.linkID == poorer.nodeID }?.state, .trashed)
        XCTAssertEqual(violations, [])
    }

    /// A kept photo with `described`, and a copy with another date, another camera, and a stored field of its own.
    private func seedConflictingPair(_ seed: String) -> (kept: PhotoUID, source: PhotoUID) {
        let pair = (
            kept: server.seedLink(digest: digest(seed)),
            source: server.seedLink(digest: digest(seed), captureTime: date(5))
        )
        server.setFingerprint(described, of: pair.kept)
        server.setFingerprint(
            ExactDuplicateFingerprint(captureTime: date(5), device: "Other Camera", mimeType: "image/heic"),
            of: pair.source)
        server.setStoredDetails([orientation], of: pair.source)
        return pair
    }

    /// The confirmed choice of `kept` with the details that the server has now, without those of `unseen`.
    private func confirmedChoice(
        of kept: PhotoUID, in groups: [ExactDuplicateGroup], unseen: PhotoUID? = nil
    ) async throws -> ExactDuplicateMergeRequest {
        let group = try XCTUnwrap(groups.first { $0.members.contains(kept) })
        var shown = try await server.nodeFacts(of: group.members).mapValues(\.fingerprint)
        if let unseen { shown[unseen] = nil }
        let pages = PageCollector()
        await finder.rankMembers(of: [group]) { await pages.add($0) }
        let read = await pages.pages.first?.facts[group.id]?[kept]
        return ExactDuplicateMergeRequest(
            group: ExactDuplicateGroup(
                contentHash: group.contentHash, hashKeyEpoch: group.hashKeyEpoch, members: group.members,
                fingerprint: described),
            confirmedChoice: kept, shown: shown, givenUp: read?.givenUp ?? [])
    }

    /// A confirmed choice lifts only the comparison of the details of the photos and of their attached files. The
    /// favorite, albums, and tags still reach the kept photo, and every other reason still keeps the whole group.
    func testAConfirmedChoiceMovesCopiesWithOtherDetailsAndKeepsEveryOtherGuard() async throws {
        let movable = seedConflictingPair("movable")
        try await server.markFavorite([movable.source])
        server.fileIntoOwnAlbum(movable.source)
        server.setTags([PhotoTag.screenshots.rawValue], of: movable.source)
        let shared = seedConflictingPair("shared")
        server.share(shared.source)
        // This copy alone could move.
        let besideShared = server.seedLink(digest: digest("shared"))
        server.setFingerprint(described, of: besideShared)
        let unreadable = seedConflictingPair("unreadable")
        server.makeDetailsUnreadable(of: unreadable.source)
        let unreadableKept = seedConflictingPair("kept unreadable")
        server.makeDetailsUnreadable(of: unreadableKept.kept)
        // The attached files with the same bytes differ in a detail and a tag, which leave with the copy.
        let video = server.seedLink(digest: digest("video"), main: movable.source)
        server.setStoredDetails([orientation], of: video)
        server.setTags([PhotoTag.livePhotos.rawValue], of: video)
        _ = server.seedLink(digest: digest("video"), main: movable.kept)
        let related = seedConflictingPair("related unreadable")
        _ = server.seedLink(digest: digest("video"), main: related.kept)
        server.makeDetailsUnreadable(of: server.seedLink(digest: digest("video"), main: related.source))
        let changed = seedConflictingPair("changed")
        let unseen = seedConflictingPair("unseen")
        let needed = seedConflictingPair("needed")
        _ = row("needed", names: needed.source.nodeID, contentHash: hash("needed"), epoch: "earlier")
        indexServer()
        let groups = try await finder.duplicateGroups().groups

        let merged = try await finder.merge([try await confirmedChoice(of: movable.kept, in: groups)])[0].get()

        XCTAssertEqual(merged, .merged(kept: movable.kept, trashed: [movable.source], keptDuplicates: [:]))
        let kept = try XCTUnwrap(server.links.first { $0.linkID == movable.kept.nodeID })
        XCTAssertTrue(kept.favorite)
        XCTAssertTrue(kept.albums.contains(.init(volumeID: "vol", albumID: "own-album")))
        XCTAssertTrue(kept.tags.contains(PhotoTag.screenshots.rawValue))
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
        let guarded = [shared, unreadable, unreadableKept, related, needed, changed, unseen]
        var requests: [ExactDuplicateMergeRequest] = []
        for pair in guarded {
            let isUnseen = pair.source == unseen.source
            requests.append(try await confirmedChoice(of: pair.kept, in: groups, unseen: isUnseen ? pair.source : nil))
        }
        // Another device adds a place after the list showed the copy.
        server.setFingerprint(
            ExactDuplicateFingerprint(
                captureTime: date(5), latitude: 1, longitude: 2, device: "Other Camera", mimeType: "image/heic"),
            of: changed.source)
        let results = await finder.merge(requests)
        for result in results.suffix(2) { XCTAssertEqual(try result.get(), .skipped(.groupChanged)) }
        XCTAssertEqual(guarded.map { state(of: $0.source) }, guarded.map { _ in .active })
        XCTAssertEqual(state(of: besideShared), .active, "the group merges only as a whole")
        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual(violations, [])
    }

    /// The check after the trash accepts only the details that the person gave up. A detail that another device adds
    /// later brings the copy back, and so does a record that names no such details.
    func testTheCheckAfterAConfirmedChoiceIgnoresOnlyTheDetailsThatItsRecordNames() async throws {
        let base = try XCTUnwrap(server)
        let journal = mergeJournal
        let later = StoredDetail(section: "Camera", field: "Later", value: Data("[1]".utf8))
        for (name, survives) in [("named", false), ("added later", true), ("no names", true)] {
            let pair = seedConflictingPair(name)
            indexServer()
            let groups = try await finder.duplicateGroups().groups
            let request = try await confirmedChoice(of: pair.kept, in: groups)
            let remote = AfterTrashRemote(base: base) { [orientation] in
                if name == "added later" { base.setStoredDetails([orientation, later], of: pair.source) }
                if name == "no names", let saved = journal.pendingMerges()?.first {
                    var strict = saved
                    strict.waivedDetails = nil
                    XCTAssertNotNil(saved.waivedDetails)
                    XCTAssertTrue(journal.clear([saved]) && journal.record([strict]))
                }
            }

            let trashes = trashCalls.count
            _ = await finder(remote: remote).merge([request])
            // A check that restores a copy leaves the record for the next check.
            for _ in 0..<2 { _ = await finder.confirmNoPendingMerges() }

            XCTAssertEqual(trashCalls.count, trashes + 1, name)
            XCTAssertEqual(state(of: pair.source), survives ? .active : .trashed, name)
            XCTAssertEqual(state(of: pair.kept), .active, name)
            XCTAssertEqual(journal.pendingMerges(), [], name)
        }
    }

    /// The files of the other copies are on the kept photo before the trash. A copy that fails keeps every photo of
    /// the group and copies nothing more.
    func testASuggestionCopiesEveryFileBeforeTheTrashAndAFailedCopyKeepsTheWholeGroup() async throws {
        typealias Failure = ExactDuplicateRelatedFileTransferError
        let offline = LibraryNetworkState(isReachable: false)
        let cases:
            [(
                name: String, reason: ExactDuplicateKeepReason?, downloads: Int, uploads: Int,
                network: LibraryNetworkState, prepare: (CopyingDuplicateRemote) -> Void
            )] = [
                ("offline", nil, 0, 0, offline, { _ in }),
                ("low data mode", .waitingForWiFi, 0, 0, .init(isConstrained: true), { _ in }),
                (
                    "device full", .deviceStorageFull, 1, 0, .init(),
                    { $0.beforeDownload = { _ in throw Failure.copyFailed(.capacity) } }
                ),
                (
                    "account full", .protonStorageFull, 1, 1, .init(),
                    { $0.beforeUpload = { _ in throw Failure.copyFailed(.accountStorage) } }
                ),
                (
                    "file never arrived", .copyFailed, 1, 1, .init(),
                    { $0.uploadOverride = { _ in PhotoUID(volumeID: "vol", nodeID: "nowhere") } }
                ),
                ("cancelled", nil, 1, 1, .init(), { $0.afterUpload = { _ in throw CancellationError() } }),
                ("copied", nil, 2, 2, .init(), { _ in }),
                // The last case, because its manifest row stays: another epoch does not prove the row's upload.
                ("needed by the local backup", .neededByLocalSource, 0, 0, .init(), { _ in }),
            ]
        for (name, reason, downloads, uploads, network, prepare) in cases {
            let base = EditScenarioServer()
            server = base
            let copies = (0..<3).map { _ in base.seedLink(digest: digest(name)) }
            for copy in copies { base.setFingerprint(copy == copies[0] ? described : bare, of: copy) }
            let remote = CopyingDuplicateRemote(base: base)
            copyRemotes.append((remote, downloads, uploads))
            for copy in copies.dropFirst() {
                _ = try remote.seed(Data("\(name) \(copy.nodeID)".utf8), under: copy, in: directory)
            }
            prepare(remote)
            let isNeeded = reason == .neededByLocalSource
            if isNeeded { _ = row("needed", names: copies[2].nodeID, contentHash: hash(name), epoch: "earlier") }
            remote.beforeTrash = {
                let kept = try await base.compound(ofMainLink: copies[0].nodeID)
                XCTAssertEqual(kept?.related.count, 2, "both files are on the kept photo before the trash")
            }
            indexServer()
            let groups = try await finder.duplicateGroups().groups
            let group = try XCTUnwrap(groups.first { $0.members.contains(copies[0]) })
            let request = ExactDuplicateMergeRequest(
                group: ExactDuplicateGroup(
                    contentHash: group.contentHash, hashKeyEpoch: group.hashKeyEpoch, members: group.members,
                    fingerprint: described),
                suggestedKept: copies[0])

            let result = await copyingFinder(remote, network: { network }).merge([request])[0]

            if name == "copied" {
                XCTAssertEqual(
                    try result.get(), .merged(kept: copies[0], trashed: Array(copies.dropFirst()), keptDuplicates: [:]))
                XCTAssertEqual(violations, [])
                continue
            }
            if let reason {
                XCTAssertEqual(
                    try result.get(),
                    .merged(
                        kept: copies[0], trashed: [],
                        keptDuplicates: [
                            copies[isNeeded ? 2 : 1]: reason, copies[isNeeded ? 1 : 2]: .keptWithItsGroup,
                        ]), name)
            } else {
                XCTAssertThrowsError(try result.get(), name) {
                    XCTAssertTrue(name == "offline" ? $0 is URLError : $0 is CancellationError)
                }
            }
            XCTAssertEqual(remote.trashes, [], name)
            XCTAssertTrue(base.links.allSatisfy { $0.state == .active }, name)
            XCTAssertEqual(mergeJournal.pendingMerges(), [], name)
            XCTAssertTrue(remote.downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, name)
            let canRetry = await finder.canRetryKeepSuggestion(request)
            XCTAssertEqual(canRetry, !isNeeded, name)
        }
    }

    @MainActor
    func testARawCategoryThatTheTimelineDoesNotKnowVetoesAKeepSuggestion() async throws {
        try await assertRawCategoryVeto(omitted: false)
    }

    @MainActor
    func testAnOmittedRawCategoryRowLeavesTheDetailsUnknown() async throws {
        try await assertRawCategoryVeto(omitted: true)
    }

    @MainActor
    private func assertRawCategoryVeto(omitted: Bool) async throws {
        let richer = server.seedLink(digest: digest("raw category"))
        let source = server.seedLink(digest: digest("raw category"))
        server.setFingerprint(described, of: richer)
        server.setFingerprint(bare, of: source)
        let unknownCategory = 9999
        XCTAssertNil(PhotoTag(rawValue: unknownCategory))
        server.addTags(Set([unknownCategory]), to: source)
        indexServer()
        let checker = CopyBoundaryChecker(base: server, omittingRawTagsOf: omitted ? source.nodeID : nil)
        let model = ExactDuplicatesModel(finder: finder(checker: checker))
        await model.load(checkAllGroups: true)
        let captureTime = date(0)
        let item = { (uid: PhotoUID) in PhotoItem(uid: uid, captureTime: captureTime, mediaType: "image/heic") }
        let group = try XCTUnwrap(model.differingGroups.first)

        XCTAssertEqual(
            model.keepAbsence(of: group, in: .differing, item: item), omitted ? .detailsUnknown : .refused(nil))
        XCTAssertTrue(model.keepSuggestions(in: .differing, item: item).isEmpty)
        if !omitted {
            server.setTags([], of: source)
            await model.load(checkAllGroups: true)
            XCTAssertEqual(model.keepSuggestions(in: .differing, item: item).map(\.keep), [richer])
        }
    }

    @MainActor
    func testKeepSuggestionsThroughTheFinderCountEachGroupByItsRealOutcome() async throws {
        // A group whose shared copy keeps the poorer copy, too; a group whose copy in a shared album does the same;
        // and 25 groups that can merge.
        let shared = (0..<3).map { _ in server.seedLink(digest: digest("shared")) }
        let sharedAlbum = (0..<3).map { _ in server.seedLink(digest: digest("shared album")) }
        let movable = (0..<25).map { index in (0..<2).map { _ in server.seedLink(digest: digest("movable \(index)")) } }
        for copies in [shared, sharedAlbum] + movable {
            server.setFingerprint(described, of: copies[0])
            for poorer in copies.dropFirst() { server.setFingerprint(bare, of: poorer) }
        }
        // Two more groups for a mixed run: one merges, the kept copy of the other changes before the merge.
        let merges = (0..<2).map { _ in server.seedLink(digest: digest("mixed merges")) }
        let changes = (0..<2).map { _ in server.seedLink(digest: digest("mixed changes")) }
        for copies in [merges, changes] {
            server.setFingerprint(described, of: copies[0])
            server.setFingerprint(bare, of: copies[1])
        }
        indexServer()
        var model: ExactDuplicatesModel?
        var progress: ExactDuplicatesModel.ProgressLine?
        var canStop: Bool?
        var stopsAfterTheFirstBatch = false
        let confirming = ExactDuplicatesModel(
            finder: finder,
            didTrash: { _ in
                // The first batch moved its copies; the app pauses in the background and the person stops.
                guard stopsAfterTheFirstBatch, let model, progress == nil else { return }
                progress = model.mergeAllLine
                canStop = model.canStopMergeAll
                model.pauseMerging()
                model.resumeMerging()
                model.stopMergeAll()
            })
        model = confirming
        await confirming.load(checkAllGroups: true)
        let item = { (uid: PhotoUID) in PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/heic") }
        let suggestions = confirming.keepSuggestions(in: .differing, item: item)
        XCTAssertEqual(suggestions.count, 29)
        server.share(shared[2])
        let suggestion = { (copy: PhotoUID) in try XCTUnwrap(suggestions.first { $0.members.contains(copy) }) }

        let alone = await confirming.confirm([try suggestion(shared[0])], in: .differing, item: item)

        XCTAssertEqual(alone.reason, .refused(.shared))
        let cards = confirming.sections(libraryRevision: 0, item: item)
        XCTAssertTrue(cards.review.contains { cards[$0]?.reason == L10n.string("duplicates.kept_reason_shared") })
        XCTAssertEqual(
            confirming.keepResult,
            ExactDuplicateMergeResult(
                title: L10n.string("duplicates.kept_title \(2)"), message: ""),
            "both copies that stayed count")
        XCTAssertEqual(Set(alone.stayed ?? []), [shared[1], shared[2]])
        XCTAssertNil(confirming.notice, "only the screen that confirmed shows the notice")

        // A mixed run of two groups: one merges, and the kept copy of the other changed since the list read it.
        server.setFingerprint(bare, of: changes[0])
        let mixed = await confirming.confirm(
            [try suggestion(merges[0]), try suggestion(changes[0])], in: .differing, item: item)
        XCTAssertEqual(mixed.moved, [merges[1]])
        XCTAssertEqual(mixed.stayed, [changes[1]])
        XCTAssertEqual(
            confirming.keepResult,
            ExactDuplicateMergeResult(
                title: L10n.string("duplicates.kept_title \(1)"),
                message: ""),
            "the run counts the merged group and the changed group")
        confirming.dismissMergeResult()
        // The new read after the changed group checks the groups again; a confirmation waits for that check.
        await confirming.load(checkAllGroups: true)

        // A shared album was added after the list read the copy. Stop follows the first batch.
        server.fileIntoSharedAlbum(sharedAlbum[2])
        stopsAfterTheFirstBatch = true
        // A suggestion whose copy to keep the rule does not choose is dropped before the merge; it still counts.
        let movableFirst = try suggestion(movable[0][0])
        let dropped = KeepSuggestion(groupID: movableFirst.groupID, members: movableFirst.members, keep: movable[0][1])
        let batch = try [suggestion(sharedAlbum[0])] + movable.map { try suggestion($0[0]) } + [dropped]
        let stopped = await confirming.confirm(batch, in: .differing, item: item)

        XCTAssertGreaterThan(progress?.fraction ?? 0, 0, "keeping every suggestion shows its progress")
        XCTAssertEqual(canStop, true)
        XCTAssertEqual(
            stopped.stop, KeepStop(merged: ExactDuplicatesModel.mergeBatchSize - 1, total: 27),
            "the refused group of the first batch did not merge")
        XCTAssertEqual(stopped.moved.count, ExactDuplicatesModel.mergeBatchSize - 1)
        XCTAssertEqual(stopped.stayed?.contains(movable[24][1]), true, "the group after Stop counts as stayed")
        XCTAssertEqual(state(of: sharedAlbum[1]), .active)
        XCTAssertEqual(violations, [])
    }

    func testTheKeptCarriesEveryRuleKeepsTheWholeGroupWhenOneCopyCannotMove() async throws {
        // Each group holds the kept copy, a poorer copy that could move, and one copy that cannot.
        let names = [
            "other details", "shared", "shared album", "unreadable", "related file", "left the library",
            "kept unreadable", "stored field that the kept copy lacks", "fresh richer copy", "fresh tie with a tag",
        ]
        let copies = names.map { name in
            let seeded = (0..<3).map { _ in server.seedLink(digest: digest(name)) }
            return (kept: seeded[0], poorer: seeded[1], blocking: seeded[2])
        }
        for copy in copies {
            server.setFingerprint(described, of: copy.kept)
            server.setFingerprint(bare, of: copy.poorer)
            server.setFingerprint(bare, of: copy.blocking)
        }
        server.setFingerprint(
            ExactDuplicateFingerprint(
                captureTime: Date(timeIntervalSince1970: 1_720_000_000), device: "Other Camera",
                mimeType: "image/heic"),
            of: copies[0].blocking)
        server.share(copies[1].blocking)
        // An own album and an album that another person shares.
        server.decorate(copies[2].blocking)
        server.makeDetailsUnreadable(of: copies[3].blocking)
        server.makeDetailsUnreadable(of: copies[6].kept)
        // A file that the kept copy lacks. Only the group in which every copy can move tries to copy it.
        for copy in [copies[1].poorer, copies[4].blocking] {
            _ = server.seedLink(digest: digest("video"), main: copy)
        }
        unavailableBudgets[ObjectIdentifier(server!)] = .init(downloads: 1, uploads: 0)
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        server.personTrash(copies[5].blocking)
        // The screen read these copies before; the fresh read finds other details.
        server.setStoredDetails(
            [StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))], of: copies[7].blocking)
        server.setFingerprint(described, of: copies[9].blocking)
        server.setTags([PhotoTag.portraits.rawValue], of: copies[9].blocking)
        server.setFingerprint(
            ExactDuplicateFingerprint(
                captureTime: Date(timeIntervalSince1970: 1_720_000_000), latitude: 10.5, longitude: -20.25,
                device: "Test Camera", pixelWidth: 4000, pixelHeight: 3000, durationSeconds: 2,
                mimeType: "image/heic"),
            of: copies[8].blocking)
        let stepsBefore = server.steps.count
        let requests = try copies.map { copy in
            let group = try XCTUnwrap(groups.first { $0.members.contains(copy.kept) })
            return ExactDuplicateMergeRequest(
                group: ExactDuplicateGroup(
                    contentHash: group.contentHash, hashKeyEpoch: group.hashKeyEpoch, members: group.members,
                    fingerprint: described),
                suggestedKept: copy.kept)
        }
        let results = await finder.merge(requests)

        let reasons: [Int: ExactDuplicateKeepReason] = [
            1: .shared, 2: .shared, 3: .unreadable, 4: .copyFailed,
        ]
        for (index, reason) in reasons {
            XCTAssertEqual(
                try results[index].get(),
                .merged(
                    kept: copies[index].kept, trashed: [],
                    keptDuplicates: [copies[index].blocking: reason, copies[index].poorer: .keptWithItsGroup]),
                "\(names[index]): every copy that stays is named")
        }
        for index in [0, 5, 7, 8] {
            XCTAssertEqual(
                try results[index].get(), .skipped(.groupChanged), "the rule no longer suggests: \(names[index])")
        }
        XCTAssertEqual(try results[6].get(), .skipped(.keptUnreadable), "the kept copy's details are unknown")
        XCTAssertEqual(
            try results[9].get(),
            .merged(kept: copies[9].kept, trashed: [copies[9].poorer, copies[9].blocking], keptDuplicates: [:]),
            "a copy with the same details leaves, and its tag moves to the kept copy")
        let tags = try XCTUnwrap(server.links.first { $0.linkID == copies[9].kept.nodeID }).tags
        XCTAssertTrue(tags.contains(PhotoTag.portraits.rawValue))
        for (index, copy) in copies.enumerated().dropLast() {
            XCTAssertEqual(state(of: copy.poorer), .active, "the poorer copy stays with its group: \(names[index])")
            if index != 5 { XCTAssertEqual(state(of: copy.blocking), .active, names[index]) }
        }
        let uploads = server.steps.dropFirst(stepsBefore).filter { $0.action.contains("upload") }
        XCTAssertEqual(uploads.count, 0, "no related file is uploaded")
        XCTAssertEqual(violations, [])
    }

    func testAMergeWritesNothingWhenTheKeptPhotoChangedItsMetadata() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let duplicate = server.seedLink(digest: digest("a"))
        for uid in [kept, duplicate] { server.setFingerprint(described, of: uid) }
        indexServer()
        let scanned = try await onlyGroup()
        let shown = try XCTUnwrap(scanned.split(by: [kept: described, duplicate: described]).first)
        // Both copies changed alike, so they still match each other, but no longer what the screen offered.
        for uid in [kept, duplicate] { server.setFingerprint(bare, of: uid) }
        let stepsBefore = server.steps.count

        let outcome = try await finder.merge(shown, keeping: kept)

        XCTAssertEqual(outcome, .skipped(.keptDetailsChanged))
        XCTAssertEqual(server.steps.count, stepsBefore, "the merge writes nothing")
    }

    // MARK: - The same copy on every device

    /// One device of the person over the shared server: its own manifest, journal, and backup dedupe. Its timeline
    /// does not know the capture dates of `unknownDates`.
    private func device(
        _ index: Int, unknownDates: Set<PhotoUID> = []
    ) throws -> (finder: ExactDuplicateFinder, manifest: UploadIdentityManifestStore) {
        let folder = directory.appendingPathComponent("device-\(index)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = try XCTUnwrap(
            UploadIdentityManifestStore(
                url: folder.appendingPathComponent(UploadIdentityManifestStore.databaseFileName)))
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: folder))
        let records = server.links.map {
            UploadRemoteContentIndexRecord(contentHash: $0.contentHash, hashKeyEpoch: epoch, remoteLinkID: $0.linkID)
        }
        XCTAssertTrue(
            manifest.seedRemoteContentIndex(
                records, unresolvedIssues: [], hashKeyEpoch: epoch,
                checkpoint: .init(eventID: "event-1", refreshedAt: Date())))
        let finder = ExactDuplicateFinder(
            checker: server,
            resolver: UploadDedupePipeline(store: manifest, checker: server, replacementJournal: journal),
            index: manifest, identities: manifest, journal: journal,
            mergeJournal: ExactDuplicateMergeJournalFileStore(accountDataDirectory: folder),
            remote: TimelineDatesRemote(base: server, unknown: unknownDates), albums: server)
        return (finder, manifest)
    }

    private func activeMains(_ contentHash: String) -> [PhotoUID] {
        server.links.filter { $0.contentHash == contentHash && $0.state == .active && $0.mainLinkID == nil }.map(\.uid)
    }

    @MainActor
    func testTenDevicesThatMergeAllAtOnceKeepTheSameCopyOfEveryGroup() async throws {
        let decorated = (0..<10).map { _ in server.seedLink(digest: digest("a")) }
        let plain = (0..<10).map { _ in server.seedLink(digest: digest("b")) }
        try await server.markFavorite(decorated)
        try await server.addPhotos([decorated[4]], toOwnAlbum: "own-album")
        for uid in plain { server.setFingerprint(described, of: uid) }
        let trashed = TrashedByDevice()
        var models: [ExactDuplicatesModel] = []
        for index in 0..<10 {
            // Every device backed up another copy, and half of the timelines miss the date of the first plain copy.
            let device = try device(index, unknownDates: index.isMultiple(of: 2) ? [] : [plain[0]])
            row("asset-a\(index)", names: decorated[index].nodeID, contentHash: hash("a"), in: device.manifest)
            row("asset-b\(index)", names: plain[index].nodeID, contentHash: hash("b"), in: device.manifest)
            let model = ExactDuplicatesModel(finder: device.finder) { trashed.add($0) }
            await model.load()
            models.append(model)
        }
        let expected = [hash("a"): decorated[4], hash("b"): plain[0]]
        for (index, model) in models.enumerated() {
            let shown = Dictionary(
                model.groups.map { ($0.scanGroup.contentHash, $0.kept) }, uniquingKeysWith: { first, _ in first })
            XCTAssertEqual(shown, expected, "device \(index) preselects the same copies")
        }

        await withTaskGroup(of: Void.self) { merges in
            for model in models { merges.addTask { await model.mergeAll() } }
        }

        XCTAssertEqual(activeMains(hash("a")), [decorated[4]], "exactly the copy that every device kept stays")
        XCTAssertEqual(activeMains(hash("b")), [plain[0]], "exactly the copy that every device kept stays")
        XCTAssertTrue(trashed.uids.isDisjoint(with: expected.values), "no device trashes the copy that another keeps")
        let keptLink = try XCTUnwrap(server.links.first { $0.linkID == decorated[4].nodeID })
        XCTAssertTrue(keptLink.favorite, "the favorite moved to the kept copy")
        XCTAssertEqual(keptLink.albums, [.init(volumeID: "vol", albumID: "own-album")])
        XCTAssertEqual(violations, [])
    }

    @MainActor
    func testMergeAllReconcilesAMemberTrashedAfterItsActiveReadBeforeItsCompoundRead() async throws {
        let result = try await memberCompoundRace(.concurrentTrash)
        XCTAssertEqual(activeMains(hash("compound-race")), [result.kept])
        XCTAssertEqual(result.second.groups.map(\.id), [])
        XCTAssertEqual(
            result.first.groups.map(\.id), [], "The joined merge must reconcile the confirmed external trash")
        XCTAssertEqual(violations, [])
        XCTAssertEqual(server.relatedFileTransferCallCount, 0)
        XCTAssertEqual(server.uploadRequestCount, 0)
    }

    @MainActor
    func testMergeAllKeepsAGenuinelyUnreadableActiveMemberAfterItsCompoundReadFails() async throws {
        let result = try await memberCompoundRace(.unreadableActive)
        let visibility = try await result.checker.linkVisibility(of: [result.source.nodeID])
        XCTAssertEqual(visibility[result.source.nodeID]?.isActiveMain, true)
        XCTAssertEqual(visibility[result.source.nodeID]?.hasExplicitPhotoState, true)
        XCTAssertEqual(result.first.groups.map(\.id), [hash("compound-race")])
        XCTAssertEqual(result.first.refusals[hash("compound-race")], .refused(.unreadable))
        XCTAssertEqual(state(of: result.source), .active)
        XCTAssertEqual(state(of: result.kept), .active)
        XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash ") })
        XCTAssertEqual(violations, [])
        XCTAssertEqual(server.relatedFileTransferCallCount, 0)
    }

    @MainActor
    func testMergeAllKeepsUnknownMemberVisibilityAfterItsCompoundReadFails() async throws {
        for mode in [MemberCompoundRaceChecker.Mode.unknownMissingEntry, .unknownState] {
            server = EditScenarioServer()
            let result = try await memberCompoundRace(mode)
            let visibility = try await result.checker.linkVisibility(of: [result.source.nodeID])
            if mode == .unknownMissingEntry {
                XCTAssertNil(visibility[result.source.nodeID])
            } else {
                XCTAssertEqual(visibility[result.source.nodeID]?.isActive, false)
                XCTAssertEqual(
                    visibility[result.source.nodeID]?.hasExplicitPhotoState, false,
                    "A false legacy boolean without explicit state must not prove inactivity")
            }
            let actual = try await server.linkVisibility(of: [result.source.nodeID])
            XCTAssertEqual(actual[result.source.nodeID]?.isActiveMain, true)
            XCTAssertEqual(result.first.groups.map(\.id), [hash("compound-race")])
            XCTAssertEqual(result.first.refusals[hash("compound-race")], .refused(.unreadable))
            XCTAssertEqual(state(of: result.source), .active)
            XCTAssertEqual(state(of: result.kept), .active)
            XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash ") })
            XCTAssertEqual(violations, [])
            XCTAssertEqual(server.relatedFileTransferCallCount, 0)
        }
    }

    @MainActor
    func testUnreadableMemberWithAChangedOrUnknownKeeperDoesNotProveNoDuplicate() async throws {
        for mode in [MemberCompoundRaceChecker.Mode.keeperTrashed, .keeperUnknown, .keeperMissing, .keeperRelated] {
            server = EditScenarioServer()
            let result = try await memberCompoundRace(mode)
            XCTAssertEqual(result.first.groups.map(\.id), [hash("compound-race")])
            XCTAssertEqual(result.first.refusals[hash("compound-race")], .refused(.unreadable))
            XCTAssertEqual(state(of: result.source), .trashed)
            XCTAssertEqual(state(of: result.kept), mode == .keeperTrashed ? .trashed : .active)
            XCTAssertEqual(
                server.steps.filter { $0.action.hasPrefix("duplicate trash ") }.count,
                1, "Only the second model may dispatch a duplicate trash")
            XCTAssertEqual(result.checker.freshVisibilityReads, 1)
            if mode == .keeperMissing || mode == .keeperRelated {
                let visibility = try await result.checker.linkVisibility(of: [result.kept.nodeID, result.source.nodeID])
                XCTAssertEqual(visibility[result.source.nodeID]?.hasExplicitPhotoState, true)
                XCTAssertEqual(visibility[result.source.nodeID]?.isActive, false)
                if mode == .keeperMissing {
                    XCTAssertNil(visibility[result.kept.nodeID])
                } else {
                    XCTAssertEqual(visibility[result.kept.nodeID]?.hasExplicitPhotoState, true)
                    XCTAssertEqual(visibility[result.kept.nodeID]?.isActive, true)
                    XCTAssertEqual(visibility[result.kept.nodeID]?.mainPhotoLinkID, result.source.nodeID)
                    XCTAssertEqual(visibility[result.kept.nodeID]?.isActiveMain, false)
                }
            }
            XCTAssertEqual(violations, [])
            XCTAssertEqual(server.relatedFileTransferCallCount, 0)
        }
    }

    func testAnOmittedMemberRefusesTheSubmittedGroupEvenWhenAnotherSourceIsActive() async throws {
        let kept = server.seedLink(digest: digest("compound-race"))
        let source = server.seedLink(digest: digest("compound-race"))
        let omitted = server.seedLink(digest: digest("compound-race"))
        indexServer()
        let group = try await onlyGroup()
        server.omitVisibility(of: [omitted.nodeID])

        let outcome = try await finder.merge(group, keeping: kept)

        XCTAssertEqual(outcome, .skipped(.groupChanged))
        XCTAssertEqual(state(of: source), .active)
        XCTAssertTrue(trashCalls.isEmpty)
    }

    @MainActor
    func testSoleKeeperVisibilityReadFailureUsesTheExistingFailedResultWithoutClearingTheGroup() async throws {
        let result = try await memberCompoundRace(.freshReadError)
        XCTAssertEqual(result.first.groups.map(\.id), [hash("compound-race")])
        result.first.checkSummary(0, of: 1, retry: false)
        XCTAssertEqual(state(of: result.source), .active)
        XCTAssertEqual(state(of: result.kept), .active)
        XCTAssertEqual(result.checker.freshVisibilityReads, 2)
        XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash ") })
        XCTAssertEqual(server.relatedFileTransferCallCount, 0)
    }

    @MainActor
    func testSoleKeeperTransientReadFailureCanRecoverThroughTheOfferedRetry() async throws {
        let result = try await memberCompoundRace(.freshReadError, offline: true)
        result.first.checkSummary(0, of: 1, retry: false)
        XCTAssertEqual(state(of: result.source), .active)
        XCTAssertEqual(state(of: result.kept), .active)
        let readsBeforeRetry = result.checker.freshVisibilityReads
        result.checker.recoverTransientFailure()
        result.first.runtimeState.update { $0.network = LibraryNetworkState() }
        XCTAssertTrue(result.first.canRetryFailedMerges)
        await result.first.retryFailedMerges()

        XCTAssertGreaterThan(result.checker.freshVisibilityReads, readsBeforeRetry)
        XCTAssertEqual(result.first.groups.map(\.id), [])
        XCTAssertNil(result.first.notice)
        XCTAssertEqual(state(of: result.source), .trashed)
        XCTAssertEqual(state(of: result.kept), .active)
        XCTAssertEqual(server.steps.filter { $0.action.hasPrefix("duplicate trash ") }.count, 1)
        XCTAssertEqual(server.relatedFileTransferCallCount, 0)
        XCTAssertEqual(violations, [])
    }

    @MainActor
    func testANonnilWrongHashCompoundNeverUsesSoleKeeperReconciliation() async throws {
        let result = try await memberCompoundRace(.wrongHash)
        XCTAssertEqual(result.first.groups.map(\.id), [hash("compound-race")])
        XCTAssertEqual(result.first.refusals[hash("compound-race")], .refused(.unreadable))
        XCTAssertEqual(result.checker.freshVisibilityReads, 0)
        XCTAssertEqual(state(of: result.source), .active)
        XCTAssertEqual(state(of: result.kept), .active)
        XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash ") })
        XCTAssertEqual(server.relatedFileTransferCallCount, 0)
    }

    func testSoleKeeperConfirmationPropagatesCancellationInsteadOfDeclaringAbsence() async throws {
        let kept = server.seedLink(digest: digest("compound-race"))
        let source = server.seedLink(digest: digest("compound-race"))
        let gate = MemberCompoundReadGate()
        let checker = MemberCompoundRaceChecker(
            base: server, kept: kept, source: source, mode: .freshReadCancellation, gate: gate)
        let original = try device(0).finder
        let finder = ExactDuplicateFinder(
            checker: checker, resolver: original.resolver, index: original.index, identities: original.identities,
            journal: original.journal, mergeJournal: original.mergeJournal, remote: original.remote,
            albums: original.albums)
        let groups = try await finder.duplicateGroups().groups
        let group = try XCTUnwrap(groups.first)
        checker.arm()
        let merging = Task { try await finder.merge(group, keeping: kept) }
        defer { gate.open() }
        let arrived = await gate.waitForArrival()
        guard arrived else {
            _ = await merging.result
            return
        }
        XCTAssertTrue(checker.sawPositiveActiveRead)
        gate.open()
        switch await merging.result {
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        case .success: XCTFail("Cancellation must propagate instead of a skipped or merged receipt")
        }
        XCTAssertEqual(checker.freshVisibilityReads, 1)
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(state(of: kept), .active)
        XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash ") })
        XCTAssertEqual(server.relatedFileTransferCallCount, 0)
    }

    /// Exercise the real models, Finder, manifests and shared server. Only the metadata read boundary is held.
    @MainActor
    private func memberCompoundRace(
        _ mode: MemberCompoundRaceChecker.Mode, offline: Bool = false
    ) async throws -> (
        first: ExactDuplicatesModel, second: ExactDuplicatesModel, kept: PhotoUID, source: PhotoUID,
        checker: MemberCompoundRaceChecker
    ) {
        let kept = server.seedLink(digest: digest("compound-race"))
        let source = server.seedLink(digest: digest("compound-race"))
        let gate = MemberCompoundReadGate()
        let checker = MemberCompoundRaceChecker(
            base: server, kept: kept, source: source, mode: mode, gate: gate)
        let original = try device(0).finder
        let firstFinder = ExactDuplicateFinder(
            checker: checker, resolver: original.resolver, index: original.index, identities: original.identities,
            journal: original.journal, mergeJournal: original.mergeJournal, remote: original.remote,
            albums: original.albums)
        let first = ExactDuplicatesModel(finder: firstFinder)
        first.runtimeState = LibraryRuntimeState()
        let second = ExactDuplicatesModel(finder: try device(1).finder)
        await first.load()
        await second.load()
        XCTAssertEqual(first.groups.first?.kept, kept)
        XCTAssertEqual(second.groups.first?.kept, kept)
        checker.arm()
        let merging = Task { await first.mergeAll() }
        defer { gate.open() }
        let arrived = await gate.waitForArrival()
        guard arrived else {
            await merging.value
            return (first, second, kept, source, checker)
        }
        XCTAssertTrue(first.isMerging)
        XCTAssertTrue(checker.sawPositiveActiveRead, "The held compound follows the merge's explicit active visibility")
        XCTAssertEqual(state(of: source), .active)
        XCTAssertEqual(state(of: kept), .active)
        if mode == .concurrentTrash || mode == .keeperUnknown || mode == .keeperTrashed || mode == .keeperMissing
            || mode == .keeperRelated
        {
            await second.mergeAll()
            XCTAssertEqual(state(of: source), .trashed)
            XCTAssertEqual(state(of: kept), .active)
            XCTAssertEqual(second.groups.map(\.id), [])
        }
        if mode == .keeperTrashed { server.personTrash(kept) }
        if offline { first.runtimeState.update { $0.network = LibraryNetworkState(isReachable: false) } }
        gate.open()
        await merging.value
        XCTAssertFalse(first.isMerging, "The test waits for the real merge to finish before reading its UI state")
        XCTAssertTrue(checker.didReadHeldCompound)
        return (first, second, kept, source, checker)
    }

    @MainActor
    func testMergeAllKeepsTheRulesCopyOfGroupsThatNobodyScrolledToOnEveryDeviceInOnePress() async throws {
        // More groups than the screen ranks when it opens, so the last ones show only the order that needs no request.
        let pairs = (0..<60).map { index in
            (server.seedLink(digest: digest("group-\(index)")), server.seedLink(digest: digest("group-\(index)")))
        }
        for (_, kept) in pairs { server.fileIntoOwnAlbum(kept) }
        var models: [ExactDuplicatesModel] = []
        for index in 0..<3 {
            let device = try device(index)
            let model = ExactDuplicatesModel(finder: device.finder)
            await model.load(checkAllGroups: true)
            models.append(model)
        }
        for model in models {
            XCTAssertTrue(model.groups.allSatisfy(\.isRanked))
            XCTAssertEqual(Set(model.groups.map(\.kept)), Set(pairs.map(\.1)))
        }

        await withTaskGroup(of: Void.self) { merges in
            for model in models { merges.addTask { await model.mergeAll() } }
        }

        for (index, pair) in pairs.enumerated() {
            XCTAssertEqual(
                activeMains(hash("group-\(index)")), [pair.1], "group \(index) keeps the copy already in the album")
        }
        for (index, model) in models.enumerated() {
            // A device can see another device's trash between planning and proof. Reload its current list.
            await model.load()
            XCTAssertEqual(model.groups.map(\.id), [], "device \(index) sees every group resolved")
        }
        XCTAssertEqual(violations, [])
    }

    /// Groups in three batches of Merge All, two copies each, without favorites.
    private func threeBatchesOfGroups() -> [(PhotoUID, PhotoUID)] {
        let pairs = (0..<(2 * ExactDuplicatesModel.mergeBatchSize + 10)).map { index in
            (server.seedLink(digest: digest("group-\(index)")), server.seedLink(digest: digest("group-\(index)")))
        }
        indexServer()
        return pairs
    }

    @MainActor
    func testMergeAllReadsTheFavoritesAndTheAlbumCoversOnceForAllItsBatches() async throws {
        let pairs = threeBatchesOfGroups()
        let model = ExactDuplicatesModel(finder: finder)
        await model.load(checkAllGroups: true)
        let readsBefore = server.readCounts

        await model.mergeAll()

        let reads = server.readCounts
        XCTAssertEqual(reads.favorites - readsBefore.favorites, 1, "one favorites listing serves every batch")
        XCTAssertEqual(reads.albumListings - readsBefore.albumListings, 1, "one album listing serves every batch")
        for (index, pair) in pairs.enumerated() {
            XCTAssertEqual(activeMains(hash("group-\(index)")), [pair.0])
        }
        XCTAssertEqual(model.groups.map(\.id), [])
        XCTAssertEqual(violations, [])
    }

    /// Two groups of two copies, sorted, and one run for both.
    func testALostConnectionEndsTheMergeBeforeTheNextGroup() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        server.isOffline = true

        let results = await finder.merge(requestsFor([(groups[0], first.0), (groups[1], second.0)]), in: run)

        XCTAssertEqual(results.count, 1, "the second group has no result")
        XCTAssertTrue(results.endsWithLostConnection)
        XCTAssertEqual(trashCalls, [])
    }

    func testLosingTheConnectionWhileReadingTheSecondVideoLeavesBothGroupsUnsent() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        let base = try XCTUnwrap(server)
        let video = base.seedLink(digest: digest("video"), main: second.0)
        _ = base.seedLink(digest: digest("video"), main: second.1)
        let requests = requestsFor([(groups[0], first.0), (groups[1], second.0)])

        // The first video read ranks the second group. The next verifies both groups before sending.
        for read in 1...2 {
            let remote = DispatchReadRemote(base: base, member: video, onRead: read) { base.isOffline = true }
            let answers = await finder(remote: remote).merge(requests, in: run)
            base.isOffline = false

            XCTAssertEqual(answers.map(\.id), groups.map(\.id))
            XCTAssertTrue(answers.endsWithLostConnection)
            for group in groups {
                XCTAssertNotNil(run.networkBeforeWriteFailure(group.id), "read \(read), group \(group.id)")
            }
            XCTAssertTrue(trashCalls.isEmpty)
            XCTAssertEqual(mergeJournal.pendingMerges(), [])
        }
        _ = await finder.merge(requests, in: run)
        XCTAssertEqual(trashCalls.count, 1)
        XCTAssertEqual([first.1, second.1].map(state), [.trashed, .trashed])
    }

    func testAnOfflineAlbumReadDoesNotReplaceAnEarlierSkip() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        try await server.markFavorite([first.1])
        let reader = finder(albums: CountingAlbums(base: server, offlineCovers: true))
        let requests = requestsFor([(groups[0], first.0), (groups[1], second.0)])

        let answers = await reader.merge(requests, in: run)

        XCTAssertEqual(answers.map(\.id), groups.map(\.id))
        XCTAssertEqual(try answers.first?.result.get(), .skipped(.preselectionChanged))
        XCTAssertTrue(answers.endsWithLostConnection)
        XCTAssertNil(run.networkBeforeWriteFailure(groups[0].id))
        XCTAssertNotNil(run.networkBeforeWriteFailure(groups[1].id))
        XCTAssertEqual(trashCalls, [])
    }

    private func twoGroupsInOneRun() async throws -> (
        first: (PhotoUID, PhotoUID), second: (PhotoUID, PhotoUID), groups: [ExactDuplicateGroup],
        run: ExactDuplicateMergeRun
    ) {
        let first = (server.seedLink(digest: digest("a")), server.seedLink(digest: digest("a")))
        let second = (server.seedLink(digest: digest("b")), server.seedLink(digest: digest("b")))
        indexServer()
        let groups = try await finder.duplicateGroups().groups.sorted { $0.members[0].nodeID < $1.members[0].nodeID }
        XCTAssertEqual(groups.count, 2)
        return (first, second, groups, ExactDuplicateMergeRun(members: groups.flatMap(\.members)))
    }

    /// A stored field that no screen shows.
    private let orientation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))

    private func preselected(_ group: ExactDuplicateGroup, _ kept: PhotoUID) -> [ExactDuplicateMergeRequest] {
        [ExactDuplicateMergeRequest(group: group, kept: kept)]
    }

    func testABatchCarriesOverAFavoriteThatAnotherDeviceSetAfterTheRunReadTheFavorites() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        server.fileIntoOwnAlbum(second.0)
        let finder = finder
        let merged = await finder.merge(requestsFor([(groups[0], first.0)]), in: run)
        XCTAssertEqual(try merged[0].result.get(), .merged(kept: first.0, trashed: [first.1], keptDuplicates: [:]))
        try await server.markFavorite([second.1])

        let next = await finder.merge(requestsFor([(groups[1], second.0)]), in: run)

        XCTAssertEqual(try next[0].result.get(), .merged(kept: second.0, trashed: [second.1], keptDuplicates: [:]))
        XCTAssertEqual(server.links.first { $0.linkID == second.0.nodeID }?.favorite, true, "the favorite moved over")
        XCTAssertEqual(violations, [])
    }

    func testABatchCarriesOverAFavoriteWhenAnotherDeviceMovedItFromTheKeptPhoto() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        try await server.markFavorite([second.0])
        server.fileIntoOwnAlbum(second.0)
        let finder = finder
        _ = await finder.merge(requestsFor([(groups[0], first.0)]), in: run)
        // Another device moves the favorite from the photo to keep to its copy.
        server.setFavorite(false, of: second.0)
        try await server.markFavorite([second.1])

        let next = await finder.merge(requestsFor([(groups[1], second.0)]), in: run)

        XCTAssertEqual(try next[0].result.get(), .merged(kept: second.0, trashed: [second.1], keptDuplicates: [:]))
        XCTAssertEqual(server.links.first { $0.linkID == second.0.nodeID }?.favorite, true, "the favorite moved over")
        XCTAssertEqual(violations, [])
    }

    func testABatchSkipsAPreselectionWhenAnotherDeviceSetAFavoriteAfterTheRunReadTheFavorites() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        let finder = finder
        let readsBefore = server.readCounts.favorites
        let merged = await finder.merge(preselected(groups[0], first.0), in: run)
        XCTAssertEqual(try merged[0].result.get(), .merged(kept: first.0, trashed: [first.1], keptDuplicates: [:]))
        // Another device marks the second copy of the next group as favorite, so every device ranks it first now.
        try await server.markFavorite([second.1])

        let skipped = await finder.merge(preselected(groups[1], second.0), in: run)

        XCTAssertEqual(
            try skipped[0].result.get(), .skipped(.preselectionChanged), "no copy that another device keeps leaves")
        XCTAssertEqual(activeMains(hash("b")).sorted { $0.nodeID < $1.nodeID }, [second.0, second.1])
        XCTAssertEqual(server.readCounts.favorites - readsBefore, 1, "the run reads its favorites once")
        XCTAssertEqual(violations, [])
    }

    func testABatchKeepsAPreselectionWhenAnotherDeviceRemovedAFavoriteAfterTheRunReadTheFavorites() async throws {
        let (first, second, groups, run) = try await twoGroupsInOneRun()
        try await server.markFavorite([second.1])
        let finder = finder
        _ = await finder.merge(preselected(groups[0], first.0), in: run)
        // Another device removes the favorite, so every device ranks the first copy first again.
        server.setFavorite(false, of: second.1)
        let writes = count("mark favorite")

        let merged = await finder.merge(preselected(groups[1], second.0), in: run)

        XCTAssertEqual(count("mark favorite"), writes)
        XCTAssertEqual(server.readCounts.favorites, 1, "the current tag settles the changed favorite")
        XCTAssertEqual(server.links.first { $0.linkID == second.0.nodeID }?.favorite, false)
        XCTAssertEqual(try merged[0].result.get(), .merged(kept: second.0, trashed: [second.1], keptDuplicates: [:]))
        XCTAssertEqual(violations, [])
    }

    func testAnOldFavoritesReadCannotReplaceTheNextScansListing() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        let gate = FinderGate()
        let context = ExactDuplicateRankingContext()
        let members = [first, second]
        context.scope(members, epoch: "old")
        let remote = HeldFavorites(base: server, gate: gate)
        let old = Task { try await context.value(for: members, epoch: "old", remote: remote) }
        await gate.waitForArrival()
        try await server.markFavorite([second])
        context.scope(members, epoch: "new")
        let current = try await context.value(for: members, epoch: "new", remote: server)
        gate.open()
        let resumed = try await old.value
        XCTAssertEqual(resumed.favorites, [second])
        let again = try await context.value(for: members, epoch: "new", remote: server)
        XCTAssertEqual(current.favorites, [second])
        XCTAssertEqual(again.favorites, [second])
        XCTAssertEqual(server.readCounts.favorites, 2)
    }

    func testTheRankingAfterAMergeReadsNoNewFavoritesListingAndKnowsTheCarriedFavorite() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let favorite = server.seedLink(digest: digest("a"))
        _ = server.seedLink(digest: digest("b"))
        _ = server.seedLink(digest: digest("b"))
        try await server.markFavorite([favorite])
        server.fileIntoOwnAlbum(kept)
        indexServer()
        let finder = finder
        let groups = try await finder.duplicateGroups().groups
        XCTAssertEqual(groups.count, 2)
        _ = await finder.rankedMembers(of: groups)
        let merged = try XCTUnwrap(groups.first { $0.members.contains(kept) })
        let other = try XCTUnwrap(groups.first { !$0.members.contains(kept) })

        let outcome = try await finder.merge(merged, keeping: kept)
        let readsBefore = server.readCounts.favorites
        let pages = PageCollector()
        await finder.rankMembers(of: [other, merged]) { await pages.add($0) }

        XCTAssertEqual(outcome, .merged(kept: kept, trashed: [favorite], keptDuplicates: [:]))
        XCTAssertEqual(server.readCounts.favorites, readsBefore, "the ranking keeps its favorites")
        let facts = await pages.pages.flatMap { $0.facts.values.flatMap { $0 } }
        XCTAssertEqual(facts.first { $0.key == kept }?.value.isFavorite, true, "the ranking knows the carried tag")
        XCTAssertEqual(violations, [])
    }

    /// More groups than the screen ranks when it opens, two copies each, the second in an album. The fallback
    /// order checks the first copy; the rule ranks the copy in the album first.
    @MainActor
    private func groupsBeyondTheRankedPages() async throws -> Set<PhotoUID> {
        let pairs = (0..<60).map { index in
            (server.seedLink(digest: digest("group-\(index)")), server.seedLink(digest: digest("group-\(index)")))
        }
        for (_, kept) in pairs { server.fileIntoOwnAlbum(kept) }
        indexServer()
        return Set(pairs.map(\.1))
    }

    @MainActor
    func testASingleMergeOfAnUnrankedGroupKeepsTheRulesCopyInOnePress() async throws {
        let albumMembers = try await groupsBeyondTheRankedPages()
        let model = ExactDuplicatesModel(finder: finder)
        await model.load()
        let unranked = model.groups.filter { !$0.isRanked }
        XCTAssertGreaterThanOrEqual(unranked.count, 2)
        let header = unranked[0]
        let viewer = unranked[1]
        XCTAssertFalse(albumMembers.contains(header.kept), "the screen checks the fallback copy")
        XCTAssertFalse(albumMembers.contains(viewer.kept), "the screen checks the fallback copy")

        await model.load(checkAllGroups: true)
        await model.merge(groupID: header.id)
        await model.merge(containing: viewer.members[1])

        for group in [header, viewer] {
            let albumMember = try XCTUnwrap(group.members.first(where: albumMembers.contains))
            XCTAssertEqual(activeMains(group.scanGroup.contentHash), [albumMember], "one press keeps the rule's copy")
            XCTAssertNil(model.group(withID: group.id))
        }
        XCTAssertNil(model.notice)
        XCTAssertEqual(violations, [])
    }

    @MainActor
    func testAFailedSingleMergeOfAnUnrankedGroupLetsMergeAllMergeItInOnePress() async throws {
        let albumMembers = try await groupsBeyondTheRankedPages()
        let model = ExactDuplicatesModel(finder: finder)
        await model.load()
        let group = try XCTUnwrap(model.groups.first { !$0.isRanked })
        await model.load(checkAllGroups: true)
        server.failNextFavoritesRead()

        await model.merge(groupID: group.id)

        XCTAssertEqual(model.notice, .failed)
        XCTAssertEqual(Set(activeMains(group.scanGroup.contentHash)), Set(group.members), "nothing moved")

        await model.mergeAll()

        XCTAssertEqual(model.groups.map(\.id), [], "every group merged in one press")
        XCTAssertEqual(Set(server.links.filter { $0.state == .active }.map(\.uid)), albumMembers)
        XCTAssertEqual(violations, [])
    }

    func testAMergeOfPreselectedPhotosReadsTheFavoritesOnceAndCarriesThemOver() async throws {
        let kept = server.seedLink(digest: digest("a"))
        let favorite = server.seedLink(digest: digest("a"))
        let otherKept = server.seedLink(digest: digest("b"))
        let otherDuplicate = server.seedLink(digest: digest("b"))
        try await server.addPhotos([kept], toOwnAlbum: "own-album")
        try await server.markFavorite([favorite])
        indexServer()
        let groups = try await finder.duplicateGroups().groups
        let readsBefore = server.readCounts.favorites

        let results = await finder.merge(
            groups.map { ExactDuplicateMergeRequest(group: $0, kept: $0.members[0]) })

        XCTAssertEqual(
            try results.map { try $0.get() }.sorted { "\($0)" < "\($1)" },
            [
                .merged(kept: kept, trashed: [favorite], keptDuplicates: [:]),
                .merged(kept: otherKept, trashed: [otherDuplicate], keptDuplicates: [:]),
            ].sorted { "\($0)" < "\($1)" })
        XCTAssertEqual(server.readCounts.favorites - readsBefore, 1, "the check and the carry-over share one listing")
        XCTAssertEqual(server.links.first { $0.linkID == kept.nodeID }?.favorite, true, "the favorite moved")
        XCTAssertEqual(violations, [])
    }

    @MainActor
    func testAFavoriteSetAfterTheScreenRankedMakesTheMergeSkipTheGroupInsteadOfTrashingTheNewFirstCopy() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        let otherFirst = server.seedLink(digest: digest("b"))
        let otherSecond = server.seedLink(digest: digest("b"))
        let rotated = server.seedLink(digest: digest("c"))
        let other = server.seedLink(digest: digest("c"))
        indexServer()
        let model = ExactDuplicatesModel(finder: finder)
        await model.load()
        let single = try XCTUnwrap(model.groups.first { $0.members.contains(first) })
        XCTAssertEqual(single.kept, first)
        XCTAssertEqual(model.groups.first { $0.members.contains(otherFirst) }?.kept, otherFirst)
        // Another device marks the second copies as favorites after this screen ranked.
        try await server.markFavorite([second, otherSecond])

        await model.merge(groupID: single.id)

        XCTAssertFalse(server.steps.contains { $0.action.hasPrefix("duplicate trash") }, "the merge trashes nothing")
        XCTAssertEqual(activeMains(hash("a")), [first, second])
        XCTAssertEqual(
            model.groups.first { $0.members.contains(first) }?.kept, second,
            "the screen reads the group again and checks the favorite")

        let item = { (uid: PhotoUID) in
            PhotoItem(uid: uid, captureTime: Date(timeIntervalSince1970: 0), mediaType: "image/heic")
        }
        let plan = model.mergePlan(libraryRevision: 0, item: item)
        XCTAssertEqual(model.group(containing: rotated)?.kept, rotated)
        server.setStoredDetails([orientation], of: rotated)
        await model.mergeAll(plan, item: item)
        XCTAssertEqual(state(of: other), .active, "a new orientation needs individual confirmation")

        XCTAssertEqual(activeMains(hash("a")), [second])
        XCTAssertEqual(activeMains(hash("b")), [otherFirst, otherSecond], "Merge All skips the other changed group")
        XCTAssertEqual(model.groups.first { $0.members.contains(otherFirst) }?.kept, otherSecond)

        await model.mergeAll()

        XCTAssertEqual(activeMains(hash("b")), [otherSecond])

        let three = (0..<3).map { _ in server.seedLink(digest: digest("single")) }
        let upright = StoredDetail(section: "Camera", field: "Orientation", value: Data("[1]".utf8))
        for copy in three { server.setStoredDetails([upright], of: copy) }
        indexServer()
        await model.load()
        let shown = try XCTUnwrap(model.group(containing: three[0]))
        XCTAssertTrue(model.canMerge(containing: three[0]))
        XCTAssertEqual(shown.kept, three[0])
        server.setStoredDetails([orientation], of: three[2])
        await model.merge(groupID: shown.id)
        XCTAssertEqual(three.map(state(of:)), [.active, .active, .active])
        XCTAssertEqual(violations, [])
    }

    /// Copies with other details: every device keeps the copy that the rule marks by the server facts of now. The mark of
    /// a device that has not seen a change yet moves nothing, with and without details that leave.
    func testOnlyTheMarkedCopyOfAGroupWithOtherDetailsIsKept() async throws {
        for givesUpDetails in [false, true] {
            let name = "gives up \(givesUpDetails)"
            let copies = (0..<3).map { _ in server.seedLink(digest: digest(name)) }
            for copy in copies { server.setFingerprint(copy == copies[2] ? bare : described, of: copy) }
            if givesUpDetails { server.setStoredDetails([orientation], of: copies[2]) }
            indexServer()
            let groups = try await finder.duplicateGroups().groups
            let request = { (kept: PhotoUID) in
                let confirmed = try await self.confirmedChoice(of: kept, in: groups)
                return givesUpDetails ? confirmed : .init(group: confirmed.group, suggestedKept: kept)
            }
            let first = try await request(copies[0])
            // Another device marks the second copy as favorite, so every device keeps that one now.
            try await server.markFavorite([copies[1]])

            let stale = await finder.merge([first])[0]

            XCTAssertEqual(try stale.get(), .skipped(.preselectionChanged), name)
            XCTAssertEqual(copies.map(state(of:)), [.active, .active, .active], name)
            let current = await finder.merge([try await request(copies[1])])[0]
            XCTAssertEqual(
                try current.get(), .merged(kept: copies[1], trashed: [copies[0], copies[2]], keptDuplicates: [:]), name)
        }
        XCTAssertEqual(violations, [])
    }

    /// Both copies have the same file, and the album ranks the first one first. A device that cannot read the file once
    /// would mark the other copy, while every other device keeps the first one.
    func testAMergeEndsWhenItCannotReadAFileThatTheMarkDependsOn() async throws {
        let copies = (0..<2).map { _ in server.seedLink(digest: digest("still")) }
        for copy in copies { _ = server.seedLink(digest: digest("video"), main: copy) }
        server.fileIntoOwnAlbum(copies[0])
        indexServer()
        let group = try await onlyGroup()
        let isFirstRead = OSAllocatedUnfairLock(initialState: true)
        let checker = CopyBoundaryChecker(
            base: server,
            compoundRewrite: { link, copy in
                guard link == copies[1].nodeID, let copy,
                    isFirstRead.withLock({ first in
                        defer { first = false }
                        return first
                    })
                else { return copy }
                return UploadRemoteCompound(
                    main: copy.main,
                    related: copy.related.map {
                        .init(
                            linkID: $0.linkID, contentHash: $0.contentHash, nameHash: $0.nameHash, mimeType: $0.mimeType
                        )
                    }, tags: copy.tags, externalIdentifier: copy.externalIdentifier, captureDate: copy.captureDate,
                    modificationDate: copy.modificationDate)
            })

        _ = await finder(checker: checker).merge(preselected(group, copies[1]))

        XCTAssertEqual(copies.map(state(of:)), [.active, .active])
        XCTAssertEqual(mergeJournal.pendingMerges(), [])
    }

    /// The marked copy can replace a rotated copy only for the losses in the confirmation. The same
    /// orientation on another photo or on an attached file is a new loss, even with an identical twin.
    func testConfirmedOrientationDoesNotCoverLaterPhotoOrAttachmentDetails() async throws {
        let turned = StoredDetail(section: "Camera", field: "Orientation", value: Data("[1]".utf8))
        for change in ["none", "photo", "attachment", "after trash", "large"] {
            let copies = server.seedLinks(
                digests: Array(repeating: digest(change), count: change == "large" ? 52 : 3))
            for copy in copies { server.setFingerprint(described, of: copy) }
            server.setStoredDetails([turned], of: copies[0])
            server.setStoredDetails([orientation], of: copies[1])
            let movie = digest("movie-\(change)")
            _ = server.seedLink(digest: movie, main: copies[0])
            let attachment = server.seedLink(digest: movie, main: copies[2])
            if change == "none" {
                // The confirmation names the lost detail of both files, although the files are alike.
                for file in [attachment, server.seedLink(digest: movie, main: copies[1])] {
                    server.setStoredDetails([orientation], of: file)
                }
            }
            indexServer()
            let groups = try await finder.duplicateGroups().groups
            let request = try await confirmedChoice(of: copies[0], in: groups)
            XCTAssertFalse(request.details.givenUp.isEmpty)
            if change == "photo" { server.setStoredDetails([orientation], of: copies[2]) }
            if change == "attachment" { server.setStoredDetails([orientation], of: attachment) }

            if change == "after trash" {
                let base = try XCTUnwrap(server)
                let remote = AfterTrashRemote(base: base) { [orientation] in
                    base.setStoredDetails([orientation], of: copies[2])
                }
                _ = await finder(remote: remote).merge([request])
                XCTAssertEqual(state(of: copies[2]), .active)
                XCTAssertEqual(mergeJournal.pendingMerges()?.count, 1)
                _ = await finder.confirmNoPendingMerges()
                XCTAssertEqual(state(of: copies[2]), .active)
                continue
            }
            if change == "large" {
                let canRetry = await finder.canRetryKeepSuggestion(request)
                XCTAssertFalse(canRetry, "One confirmation does not cover several trash requests")
            }
            _ = try await finder.merge([request])[0].get()

            XCTAssertEqual(copies.filter { state(of: $0) == .active }, change == "none" ? [copies[0]] : copies, change)
            XCTAssertEqual(mergeJournal.pendingMerges(), [])
        }
        XCTAssertEqual(violations, [])
    }

    func testOnlyTheNewWinnerCanReplaceAnOutdatedPreselection() async throws {
        let first = server.seedLink(digest: digest("a"))
        let second = server.seedLink(digest: digest("a"))
        indexServer()
        let group = try await onlyGroup()
        try await server.markFavorite([second])
        let stepsBefore = server.steps.count

        let preselected = try await finder.merge(group, keeping: first)

        XCTAssertEqual(preselected, .skipped(.preselectionChanged))
        XCTAssertEqual(server.steps.count, stepsBefore, "the merge writes nothing")

        let merged = try await finder.merge(group, keeping: second)
        XCTAssertEqual(merged, .merged(kept: second, trashed: [first], keptDuplicates: [:]))
        XCTAssertEqual(server.links.first { $0.linkID == second.nodeID }?.favorite, true)
    }

    // MARK: - Possibly the same photo

    private func libraryPhoto(_ node: String, second offset: TimeInterval = 0, type: String = "image/jpeg") -> PhotoItem
    {
        PhotoItem(uid: PhotoUID(volumeID: "vol", nodeID: node), captureTime: date(offset), mediaType: type)
    }

    func testPossibleDuplicatesReadOnlyTheCandidatesAndGroupThemByThePolicy() async throws {
        let (a, b, c) = (libraryPhoto("a"), libraryPhoto("b"), libraryPhoto("c"))
        server.setLibraryItems([a, b, c, libraryPhoto("other-second", second: 1), libraryPhoto("v", type: "video/mp4")])
        server.setFingerprint(ExactDuplicateFingerprint.possiblePhoto(), of: a.uid)
        server.setFingerprint(ExactDuplicateFingerprint.possiblePhoto(type: "image/heic"), of: b.uid)
        server.setNodeSize(4_000_000, of: a.uid)
        server.setNodeSize(1_500_000, of: b.uid)
        let sameBytes = ExactDuplicateGroup(contentHash: "h", hashKeyEpoch: epoch, members: [b.uid, c.uid])

        let finder = finder
        let started = AsyncStream<Task<PossibleDuplicateScan?, Never>>.makeStream()
        try await finder.excludingMerges {
            started.continuation.yield(
                Task {
                    await finder.possibleDuplicates(
                        excluding: [sameBytes.members],
                        policy: PossibleDuplicatePolicy(rule: .strict, includesVideos: true)
                    ).scan
                })
            let waits = await pollUntil { finder.mergeTurns.waiting == 1 }
            XCTAssertTrue(waits, "the check waits while a merge holds the turn")
            XCTAssertEqual(server.readCounts.sharingMembers, 0)
        }
        var checks = started.stream.makeAsyncIterator()
        let scan = await checks.next()?.value

        XCTAssertEqual(scan?.groups, [PossibleDuplicateGroup(members: [a.uid, b.uid], differences: [.fileType])])
        XCTAssertEqual(scan?.byteSizes, [a.uid: 4_000_000, b.uid: 1_500_000])
        XCTAssertEqual(
            scan?.fingerprints,
            [
                a.uid: ExactDuplicateFingerprint.possiblePhoto(),
                b.uid: ExactDuplicateFingerprint.possiblePhoto(type: "image/heic"),
            ])
        XCTAssertEqual(server.readCounts.sharingMembers, 2, "only the candidates cost a node read")
    }

    func testAFailedReadLeavesOutOnlyItsCandidateGroup() async {
        let early = [libraryPhoto("a"), libraryPhoto("b")]
        let late = [libraryPhoto("x", second: 7), libraryPhoto("y", second: 7)]
        server.setLibraryItems(early + late)
        for item in early { server.setFingerprint(ExactDuplicateFingerprint.possiblePhoto(), of: item.uid) }
        for item in late {
            server.setFingerprint(
                .possiblePhoto(type: item.uid.nodeID == "x" ? "image/jpeg" : "image/png", second: 7), of: item.uid)
        }
        server.loseNode(early[1].uid)

        let scan = await finder.possibleDuplicates(
            excluding: [], policy: PossibleDuplicatePolicy(rule: .sameShape, includesVideos: true)
        ).scan

        XCTAssertEqual(scan?.groups, [PossibleDuplicateGroup(members: late.map(\.uid), differences: [.fileType])])
    }

    func testALibraryWithoutCandidatesCostsNoRead() async {
        server.setLibraryItems([libraryPhoto("a"), libraryPhoto("b", second: 1), libraryPhoto("v", type: "video/mp4")])

        let scan = await finder.possibleDuplicates(
            excluding: [], policy: PossibleDuplicatePolicy(rule: .sameSecond, includesVideos: true))

        XCTAssertEqual(scan, .checked(PossibleDuplicateScan()))
        XCTAssertEqual(server.readCounts.sharingMembers, 0)
    }

    func testAnUnreadableTimelineGivesNoResultInsteadOfNoGroups() async {
        server.setLibraryItems(nil)

        let scan = await finder.possibleDuplicates(
            excluding: [], policy: PossibleDuplicatePolicy(rule: .sameSecond, includesVideos: true))

        XCTAssertEqual(scan, .failed, "an unknown library must not read as a library without possible duplicates")
        XCTAssertEqual(server.readCounts.sharingMembers, 0)
    }
}

/// Holds the merge after its trash moved the photos, like a process that ends there.
private final class TrashStoppingRemote: EditScenarioDuplicateRemote, @unchecked Sendable {
    let base: EditScenarioServer
    let gate = FinderGate()
    /// A cancellation while the gate holds the trash fails its answer, as a cancelled request does.
    let throwsWhenCancelled: Bool
    private let target: PhotoUID?
    private let removeKeeper: PhotoUID?

    init(
        base: EditScenarioServer, throwsWhenCancelled: Bool = false, target: PhotoUID? = nil,
        removeKeeper: PhotoUID? = nil
    ) {
        self.base = base
        self.throwsWhenCancelled = throwsWhenCancelled
        self.target = target
        self.removeKeeper = removeKeeper
    }

    func trashDuplicates(_ uids: [PhotoUID]) async throws {
        let holdsRequest = target.map(uids.contains) ?? true
        if holdsRequest, let removeKeeper { base.trashAfterDuplicateTrash = removeKeeper.nodeID }
        try await base.trashDuplicates(uids)
        if holdsRequest { await gate.pass() }
        if throwsWhenCancelled { try Task.checkCancellation() }
    }
}

/// Performs a second device's action before a successful trash answer reaches the finder.
private struct AfterTrashRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let action: @Sendable () -> Void

    func trashDuplicates(_ uids: [PhotoUID]) async throws {
        try await base.trashDuplicates(uids)
        action()
    }
}

/// Names `volumeID` as the own volume, or fails that read without one.
private struct OwnVolumeRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let volumeID: String?

    func ownPhotosVolumeID() async throws -> String {
        guard let volumeID else { throw UploadError.permissionDenied("fixture") }
        return volumeID
    }
}

private struct SharedMemberFactsRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let member: PhotoUID
    private let read = CopyEvidenceSwitch()

    func nodeFacts(of uids: [PhotoUID]) async throws -> [PhotoUID: ExactDuplicateNodeFacts] {
        if uids.contains(member) {
            if read.isSet { base.setTags([PhotoTag.screenshots.rawValue], of: member) }
            read.set()
        }
        return try await base.nodeFacts(of: uids)
    }
}

private struct LastHolderFactsRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let holder: PhotoUID
    var others: [PhotoUID] = []
    let beforeFinalRead: @Sendable () -> Void

    func nodeFacts(of uids: [PhotoUID]) async throws -> [PhotoUID: ExactDuplicateNodeFacts] {
        if uids == [holder] + others { beforeFinalRead() }
        return try await base.nodeFacts(of: uids)
    }
}

/// Holds every restore before it reaches the server while its gate is closed, and counts the restores that arrived.
private final class RestoreGatedRemote: EditScenarioDuplicateRemote, @unchecked Sendable {
    let base: EditScenarioServer
    let gate = FinderGate()
    private let lock = NSLock()
    private var _arrivals = 0

    init(base: EditScenarioServer) { self.base = base }

    var arrivals: Int { lock.withLock { _arrivals } }

    func restoreDuplicates(_ uids: [PhotoUID]) async throws {
        lock.withLock { _arrivals += 1 }
        await gate.pass()
        try await base.restoreDuplicates(uids)
    }
}

private actor DispatchMilestone {
    private var armed = false

    func arm() { armed = true }

    func consume() -> Bool {
        defer { armed = false }
        return armed
    }
}

/// The backend writes at most 50 links in one HTTP call.
private struct ChunkingTrashRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer

    func trashDuplicates(_ uids: [PhotoUID]) async throws {
        try await base.trashDuplicates(Array(uids.prefix(50)))
        let remaining = Array(uids.dropFirst(50))
        guard let last = remaining.first else { return }
        base.setTags([9999], of: last)
        try await base.trashDuplicates(remaining)
    }
}

/// The device timeline can have missing or stale capture dates.
private struct TimelineDatesRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let unknown: Set<PhotoUID>
    var stale: [PhotoUID: Date] = [:]

    func captureDates(of uids: [PhotoUID]) async -> [PhotoUID: Date] {
        let current = await base.captureDates(of: uids)
        return current.filter { !unknown.contains($0.key) }
            .merging(stale.filter { uids.contains($0.key) }) { _, stored in stored }
    }
}

/// Runs `before` right before each trash, for example the trash of another device.
private struct BeforeTrashRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let before: @Sendable ([PhotoUID]) async -> Void

    func trashDuplicates(_ uids: [PhotoUID]) async throws {
        await before(uids)
        try await base.trashDuplicates(uids)
    }
}

/// Holds callers until `count` callers arrived, or for at most 10 seconds, so a missing caller fails the test instead
/// of hanging it.
private actor FinderBarrier {
    private let count: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    init(count: Int) { self.count = count }

    func arrive() async {
        guard !isOpen else { return }
        if waiters.count + 1 >= count {
            release()
            return
        }
        if waiters.isEmpty {
            Task {
                try? await Task.sleep(for: .seconds(10))
                await self.release()
            }
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// The photos that the merges of all devices moved to Recently Deleted.
@MainActor
private final class TrashedByDevice {
    private(set) var uids: Set<PhotoUID> = []
    func add(_ trashed: [PhotoUID]) { uids.formUnion(trashed) }
}

/// Changes the server on the selected read of a member, by default at dispatch.
private actor DispatchReadRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let member: PhotoUID
    let beforeRead: @Sendable () -> Void
    private var remainingReads: Int

    init(base: EditScenarioServer, member: PhotoUID, onRead: Int = 2, beforeRead: @escaping @Sendable () -> Void) {
        self.base = base
        self.member = member
        remainingReads = onRead
        self.beforeRead = beforeRead
    }

    func nodeFacts(of uids: [PhotoUID]) async throws -> [PhotoUID: ExactDuplicateNodeFacts] {
        if uids.contains(member) {
            remainingReads -= 1
            if remainingReads == 0 { beforeRead() }
        }
        return try await base.nodeFacts(of: uids)
    }
}

private struct HeldFavorites: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let gate: FinderGate

    func favoriteUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID> {
        let favorites = try await base.favoriteUIDs(among: uids)
        await gate.pass()
        return favorites
    }
}

/// Leaves one photo out of every node read.
private struct MemberDroppingRemote: EditScenarioDuplicateRemote {
    let base: EditScenarioServer
    let drop: PhotoUID
    var refuseOnRetry: PhotoUID?
    var changesVolume = false

    func nodeFacts(of uids: [PhotoUID]) async throws -> [PhotoUID: ExactDuplicateNodeFacts] {
        if let refuseOnRetry, uids.contains(refuseOnRetry), !uids.contains(drop) {
            throw UploadError.backend("The completed group cannot be read again")
        }
        var read = try await base.nodeFacts(of: uids)
        if let dropped = read.removeValue(forKey: drop), changesVolume {
            read[PhotoUID(volumeID: "other", nodeID: drop.nodeID)] = dropped
        }
        return read
    }
}

/// Holds callers until it opens.
private actor FinderGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrived = false
    private let arrival = XCTestExpectation(description: "Held operation arrived")

    func waitForArrival() async {
        let result = await XCTWaiter.fulfillment(of: [arrival], timeout: 5)
        if result != .completed { release() }
        XCTAssertEqual(result, .completed, "The held route must actually execute")
    }

    var hasWaiters: Bool { !waiters.isEmpty }

    func pass() async {
        if !arrived { arrival.fulfill() }
        arrived = true
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    nonisolated func open() { Task { await self.release() } }

    private func release() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private actor PageCollector {
    private(set) var pages: [ExactDuplicateRankingPage] = []
    func add(_ page: ExactDuplicateRankingPage) { pages.append(page) }
}

private actor ProgressLog {
    private(set) var steps: [UploadRemoteIndexPreparationProgress] = []
    func append(_ step: UploadRemoteIndexPreparationProgress) { steps.append(step) }
}

/// Empties the trash of the server once its gate opens, and counts the emptyings that arrived.
private final class GatedServerTrash: TrashProvider, @unchecked Sendable {
    let server: EditScenarioServer
    let gate = FinderGate()
    private let lock = NSLock()
    private var count = 0

    init(server: EditScenarioServer) { self.server = server }

    var arrivals: Int { lock.withLock { count } }

    func trash(_ uids: [PhotoUID]) async throws {}
    func restore(_ uids: [PhotoUID]) async throws {}
    func emptyTrash() async throws {
        lock.withLock { count += 1 }
        await gate.pass()
        server.personEmptyTrash()
    }
}

private final class CountingTrash: TrashProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var emptied: Int { lock.withLock { count } }

    func trash(_ uids: [PhotoUID]) async throws {}
    func restore(_ uids: [PhotoUID]) async throws {}
    func emptyTrash() async throws { lock.withLock { count += 1 } }
}

private final class CountingIdentityStore: UploadIdentityStore, @unchecked Sendable {
    struct Reads: Equatable {
        var single = 0
        var batch = 0
    }

    private let base: UploadIdentityManifestStore
    private let lock = NSLock()
    private var counted = Reads()
    var afterOwnerSnapshot: (@Sendable () -> Void)?
    /// The batch owner read cannot tell which sources own the links.
    var beforeVerifiedRebind: (() -> Void)?
    var ownersUnknown = false

    init(base: UploadIdentityManifestStore) { self.base = base }

    var reads: Reads { lock.withLock { counted } }

    func record(for source: UploadSourceIdentity) -> UploadIdentityRecord? { base.record(for: source) }
    func trustedRecords(contentHash: String, hashKeyEpoch: String, limit: Int) -> [UploadIdentityRecord] {
        base.trustedRecords(contentHash: contentHash, hashKeyEpoch: hashKeyEpoch, limit: limit)
    }
    func upsert(_ record: UploadIdentityRecord) -> Bool { base.upsert(record) }
    func sources(withRemoteLinkID linkID: String) -> [UploadSourceIdentity]? {
        lock.withLock { counted.single += 1 }
        return base.sources(withRemoteLinkID: linkID)
    }
    func sources(withRemoteLinkIDs linkIDs: Set<String>, in volumeID: String?) -> [String: [UploadSourceIdentity]]? {
        lock.withLock { counted.batch += 1 }
        let snapshot = base.sources(withRemoteLinkIDs: linkIDs, in: volumeID)
        afterOwnerSnapshot?()
        return ownersUnknown ? nil : snapshot
    }
    func forgetRemoteLinks(_ linkIDs: Set<String>, of source: UploadSourceIdentity, in volumeID: String?) -> Bool {
        base.forgetRemoteLinks(linkIDs, of: source, in: volumeID)
    }
    func rebindRemoteLinks(_ moves: [UploadRemoteLinkMove], hashKeyEpoch: String) -> Bool {
        base.rebindRemoteLinks(moves, hashKeyEpoch: hashKeyEpoch)
    }
    func rebindVerifiedRemoteLinks(
        _ groups: [[UploadRemoteLinkMove]], hashKeyEpoch: String, expectedOwners: [String: [UploadSourceIdentity]]
    ) -> Set<Int>? {
        beforeVerifiedRebind?()
        return base.rebindVerifiedRemoteLinks(groups, hashKeyEpoch: hashKeyEpoch, expectedOwners: expectedOwners)
    }
}

/// Counts the album reads.
/// Caches every membership read like the album repository, and reads the server for `currentAlbums`.
private final class CachingAlbums: SeriesAlbumCarryOver, @unchecked Sendable {
    private let base: EditScenarioServer
    private let lock = NSLock()
    private var cache: [PhotoUID: [SeriesAlbumReference]] = [:]

    init(base: EditScenarioServer) { self.base = base }

    func albums(containing uid: PhotoUID) async throws -> [SeriesAlbumReference] {
        try await albums(containing: [uid])[uid] ?? []
    }
    func albums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        var result: [PhotoUID: [SeriesAlbumReference]] = [:]
        for uid in uids {
            if let cached = lock.withLock({ cache[uid] }) {
                result[uid] = cached
            } else {
                let read = try await base.albums(containing: uid)
                lock.withLock { cache[uid] = read }
                result[uid] = read
            }
        }
        return result
    }
    func currentAlbums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        var result: [PhotoUID: [SeriesAlbumReference]] = [:]
        for uid in uids { result[uid] = try await base.albums(containing: uid) }
        lock.withLock { cache.merge(result) { _, new in new } }
        return result
    }
    func addPhotos(_ uids: [PhotoUID], toOwnAlbum albumID: String) async throws {
        try await base.addPhotos(uids, toOwnAlbum: albumID)
    }
    func ownAlbumCovers() async throws -> [String: String] { try await base.ownAlbumCovers() }
    func setCover(_ uid: PhotoUID, ofOwnAlbum albumID: String) async throws {
        try await base.setCover(uid, ofOwnAlbum: albumID)
    }
}

private final class CountingAlbums: SeriesAlbumCarryOver, @unchecked Sendable {
    struct Reads: Equatable {
        var single = 0
        var batch = 0
    }

    private let base: EditScenarioServer
    private let lock = NSLock()
    private var counted = Reads()

    private let offlineCovers: Bool

    init(base: EditScenarioServer, offlineCovers: Bool = false) {
        self.base = base
        self.offlineCovers = offlineCovers
    }

    func ownAlbumCovers() async throws -> [String: String] {
        if offlineCovers { throw URLError(.notConnectedToInternet) }
        return try await base.ownAlbumCovers()
    }

    var reads: Reads { lock.withLock { counted } }

    func albums(containing uid: PhotoUID) async throws -> [SeriesAlbumReference] {
        lock.withLock { counted.single += 1 }
        return try await base.albums(containing: uid)
    }
    func albums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        lock.withLock { counted.batch += 1 }
        var albumsByPhoto: [PhotoUID: [SeriesAlbumReference]] = [:]
        for uid in uids { albumsByPhoto[uid] = try await base.albums(containing: uid) }
        return albumsByPhoto
    }
    func addPhotos(_ uids: [PhotoUID], toOwnAlbum albumID: String) async throws {
        try await base.addPhotos(uids, toOwnAlbum: albumID)
    }
}

@MainActor
private final class ShownLines {
    private(set) var values: [ExactDuplicatesModel.ProgressLine] = []
    var firstReport: (@Sendable (Int64, Int64) -> Void)?
    func append(_ line: ExactDuplicatesModel.ProgressLine?) { if let line { values.append(line) } }
}

/// Uses the production staging/hash route and the same server for the uploaded related link and the trash.
private final class CopyingDuplicateRemote: EditScenarioDuplicateRemote, @unchecked Sendable {
    let base: EditScenarioServer
    private let lock = NSLock()
    private var bytesByLink: [PhotoUID: Data] = [:]
    private var recordedDownloads: [URL] = []
    private var recordedRequests: [PhotoUploadRequest] = []
    var beforeTrash: (@Sendable () async throws -> Void)?
    var beforeDownload: (@Sendable (URL) throws -> Void)?
    var beforeStream: (@Sendable () async throws -> Void)?
    var afterDownload: (@Sendable (URL) async throws -> Void)?
    var beforeUpload: (@Sendable (PhotoUploadRequest) async throws -> Void)?
    var afterAddingTags: (@Sendable () throws -> Void)?
    var afterUpload: (@Sendable (PhotoUID) async throws -> Void)?
    var uploadOverride: (@Sendable (PhotoUploadRequest) async throws -> PhotoUID)?
    var unavailableUpload = false
    private var recordedPolicies: [Bool] = []
    private var recordedTrashes: [[PhotoUID]] = []
    private var streams = 0
    private let transfer: ExactDuplicateRelatedFileTransfer

    static let metadata = SeriesMemberSource(
        filename: "related.jpg", mediaType: "image/jpeg", captureTime: Date(timeIntervalSince1970: 1),
        modificationDate: Date(timeIntervalSince1970: 2),
        additionalMetadata: [
            PhotoUploadAdditionalMetadata(name: "Camera", utf8JsonValue: Data(#"{"Test":1}"#.utf8))
        ])

    init(base: EditScenarioServer, transfer: ExactDuplicateRelatedFileTransfer? = nil) {
        self.base = base
        self.transfer =
            transfer
            ?? ExactDuplicateRelatedFileTransfer(
                availableCapacity: { _ in Int64.max }, networkState: { LibraryNetworkState() })
    }
    var downloads: [URL] { lock.withLock { recordedDownloads } }
    var requests: [PhotoUploadRequest] { lock.withLock { recordedRequests } }
    var downloadPolicies: [Bool] { lock.withLock { recordedPolicies } }
    var streamCount: Int { lock.withLock { streams } }
    var trashes: [[PhotoUID]] { lock.withLock { recordedTrashes } }

    func digest(of bytes: Data, in directory: URL) throws -> Data {
        let file = directory.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try UploadContentSHA1.digest(ofFileAt: file)
    }

    func seed(_ bytes: Data, under main: PhotoUID, in directory: URL) throws -> PhotoUID {
        let uid = base.seedLink(digest: try digest(of: bytes, in: directory), main: main)
        lock.withLock { bytesByLink[uid] = bytes }
        return uid
    }

    func downloadRelatedFile(
        _ uid: PhotoUID, to destination: URL, allowsExpensiveNetwork: Bool
    ) async throws -> SeriesMemberSource {
        let bytes = try lock.withLock {
            recordedDownloads.append(destination)
            recordedPolicies.append(allowsExpensiveNetwork)
            guard let bytes = bytesByLink[uid] else { throw ExactDuplicateRelatedFileTransferError.unavailable }
            return bytes
        }
        try beforeDownload?(destination)
        let metadata = try await transfer.download(
            to: destination, allowsExpensiveNetwork: allowsExpensiveNetwork,
            source: { ExactDuplicateRelatedFileSource(metadata: Self.metadata, claimedSize: Int64(bytes.count)) },
            stream: { [self] consume in
                lock.withLock { streams += 1 }
                try await beforeStream?()
                try await consume(bytes)
            })
        do { try await afterDownload?(destination) } catch {
            try transfer.discard(destination)
            throw error
        }
        return metadata
    }

    func uploadRelatedFile(_ request: PhotoUploadRequest) async throws -> PhotoUID {
        lock.withLock { recordedRequests.append(request) }
        if unavailableUpload { throw ExactDuplicateRelatedFileTransferError.unavailable }
        return try await transfer.upload(request) { [self] checked in
            try await beforeUpload?(checked)
            try Task.checkCancellation()
            // Proton refuses an attached file of a photo that is in an album.
            let main = base.links.first { $0.linkID == checked.mainPhotoUID?.nodeID }
            if main?.albums.contains(where: { $0.volumeID == "vol" }) == true {
                throw UploadError.serviceRejected(code: 422)
            }
            let uid: PhotoUID
            if let uploadOverride {
                uid = try await uploadOverride(checked)
            } else {
                uid = try await base.upload(checked, onProgress: { _ in })
            }
            try await afterUpload?(uid)
            return uid
        }
    }

    func addTags(_ tags: [Int], to uid: PhotoUID) async throws {
        try await base.addTags(tags, to: uid)
        try afterAddingTags?()
    }

    func trashDuplicates(_ uids: [PhotoUID]) async throws {
        lock.withLock { recordedTrashes.append(uids) }
        try await beforeTrash?()
        try await base.trashDuplicates(uids)
    }
}

private final class CopyPolicySequence: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [Bool]
    private var position = 0
    init(_ values: [Bool]) { self.values = values }
    var reads: Int { lock.withLock { position } }
    func next() -> Bool {
        lock.withLock {
            defer { position += 1 }
            return position < values.count ? values[position] : false
        }
    }
}

/// Keep exact per-server transfer accounting while the default remote continues to throw typed unavailable.
private final class UnavailableCopyProbe: EditScenarioDuplicateRemote, @unchecked Sendable {
    struct Counts: Equatable {
        var downloads = 0
        var uploads = 0
    }
    let base: EditScenarioServer
    private let lock = NSLock()
    private var counted = Counts()
    init(base: EditScenarioServer) { self.base = base }
    var counts: Counts { lock.withLock { counted } }
    func downloadRelatedFile(
        _ uid: PhotoUID, to destination: URL, allowsExpensiveNetwork: Bool
    ) async throws -> SeriesMemberSource {
        lock.withLock { counted.downloads += 1 }
        return try await base.downloadRelatedFile(uid, to: destination, allowsExpensiveNetwork: allowsExpensiveNetwork)
    }
    func uploadRelatedFile(_ request: PhotoUploadRequest) async throws -> PhotoUID {
        lock.withLock { counted.uploads += 1 }
        return try await base.uploadRelatedFile(request)
    }
}

/// Holds the actual pre-trash lineage read after copy verification, while all other merge reads use the same server.
private struct CopyBoundaryChecker: UploadDuplicateChecking {
    let base: EditScenarioServer
    var beforeSuccessors: @Sendable () async -> Void = {}
    var epoch: (@Sendable () async throws -> String)?
    /// Replaces the answer of a compound read, for example a main file whose content changed on the server.
    var compoundRewrite: (@Sendable (String, UploadRemoteCompound?) -> UploadRemoteCompound?)?
    var trashedCompoundRewrite: (@Sendable (String, UploadRemoteCompound?) -> UploadRemoteCompound?)?
    var beforeVisibility: (@Sendable () async throws -> Void)?
    /// Observes every link-state read, for example to count them.
    var visibilityRead: (@Sendable ([String]) -> Void)?
    /// Replaces the answer of a link-state read, for example an answer that omits a link.
    var visibilityRewrite: (@Sendable ([String], [String: RemoteLinkVisibility]) -> [String: RemoteLinkVisibility])?
    /// The server answers incompletely: like the Proton backend, a read that requires a complete answer throws.
    var answersIncompletely = false
    var tagReadOffline = false
    var omittingRawTagsOf: String?
    var malformedVisibilityFor: String?
    func reviewTags(ofMainLinks linkIDs: [String]) async throws -> [String: Set<Int>]? {
        if tagReadOffline { throw URLError(.networkConnectionLost) }
        return try await base.reviewTags(ofMainLinks: linkIDs.filter { $0 != omittingRawTagsOf })
    }
    func nameHash(forCorrectedName name: String) async throws -> String {
        try await base.nameHash(forCorrectedName: name)
    }
    func contentHash(forSHA1Hex sha1Hex: String) async throws -> String {
        try await base.contentHash(forSHA1Hex: sha1Hex)
    }
    func findDuplicates(nameHashes: [String]) async throws -> [RemotePhotoDuplicate] {
        try await base.findDuplicates(nameHashes: nameHashes)
    }
    func relatedPhotoLinkIDs(ofMainLinkID mainLinkID: String) async throws -> Set<String> {
        try await base.relatedPhotoLinkIDs(ofMainLinkID: mainLinkID)
    }
    func linkVisibility(of linkIDs: [String]) async throws -> [String: RemoteLinkVisibility] {
        try await linkVisibility(of: linkIDs, requiresCompleteResponse: true)
    }
    func linkVisibility(
        of linkIDs: [String], requiresCompleteResponse: Bool
    ) async throws -> [String: RemoteLinkVisibility] {
        try await beforeVisibility?()
        visibilityRead?(linkIDs)
        if requiresCompleteResponse
            && (answersIncompletely || malformedVisibilityFor.map(linkIDs.contains) == true)
        {
            throw UploadError.internalFailure(.linkVisibilityIncomplete)
        }
        let answer = try await base.linkVisibility(of: linkIDs)
        return visibilityRewrite.map { $0(linkIDs, answer) } ?? answer
    }
    func compound(ofTrashedMainLink linkID: String) async throws -> UploadRemoteCompound? {
        let read = try await base.compound(ofTrashedMainLink: linkID)
        return trashedCompoundRewrite.map { $0(linkID, read) } ?? read
    }

    func compound(ofMainLink linkID: String) async throws -> UploadRemoteCompound? {
        let read = try await base.compound(ofMainLink: linkID)
        return compoundRewrite.map { $0(linkID, read) } ?? read
    }
    func hashKeyEpoch() async throws -> String {
        if let epoch { return try await epoch() }
        return try await base.hashKeyEpoch()
    }
    func replacingMainLinkIDs(ofReplacedLink linkID: String) async throws -> (links: Set<String>, complete: Bool) {
        await beforeSuccessors()
        return try await base.replacingMainLinkIDs(ofReplacedLink: linkID)
    }
}

/// Revoke the real run synchronously after the real journal has recorded its intent.
private struct CopyStoppingJournal: ExactDuplicateMergeJournaling {
    let base: ExactDuplicateMergeJournalFileStore
    let onRecord: @Sendable () -> Void
    var canWriteEvidence: Bool = true
    var canWriteNewChildIDs: Bool = true
    var canClear: Bool = true
    func prepareForWrites() -> ExactDuplicateMergeJournalState { base.prepareForWrites() }
    func pendingMerges() -> [ExactDuplicateMergeIntent]? { base.pendingMerges() }
    func record(_ intents: [ExactDuplicateMergeIntent]) -> Bool {
        let recorded = base.record(intents)
        if recorded { onRecord() }
        return recorded
    }
    func updateRecoveryEvidence(
        from previous: ExactDuplicateMergeIntent, to current: ExactDuplicateMergeIntent
    ) -> Bool {
        canWriteEvidence && base.updateRecoveryEvidence(from: previous, to: current)
    }
    func recordIncompleteRecovery(
        from previous: ExactDuplicateMergeIntent, to current: ExactDuplicateMergeIntent
    ) -> Bool {
        let knownNames = previous.recoveryRequirements?.mapValues(\.namedRelatedLinks) ?? [:]
        if !canWriteNewChildIDs,
            current.recoveryRequirements?.contains(where: { link, required in
                !required.namedRelatedLinks.isSubset(of: knownNames[link, default: []])
            }) == true
        {
            return false
        }
        return base.recordIncompleteRecovery(from: previous, to: current)
    }
    func clear(_ intents: [ExactDuplicateMergeIntent]) -> Bool { canClear && base.clear(intents) }
}

private final class VisibilityReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    var calls: [[String]] { lock.withLock { recorded } }
    func record(_ linkIDs: [String]) { lock.withLock { recorded.append(linkIDs) } }
}

private final class CopyEvidenceSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

private final class CopyTaskCanceller: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (@Sendable () -> Void)?
    func register(_ body: @escaping @Sendable () -> Void) { lock.withLock { cancellation = body } }
    func cancel() { lock.withLock { cancellation }?() }
}

/// Test-local proxy: preserve server behavior except the explicitly selected unreadable/unknown control.
private final class MemberCompoundRaceChecker: UploadDuplicateChecking, @unchecked Sendable {
    enum Mode: Equatable {
        case concurrentTrash, unreadableActive, unknownMissingEntry, unknownState
        case keeperTrashed, keeperUnknown, keeperMissing, keeperRelated
        case freshReadError, wrongHash, freshReadCancellation
    }
    let base: EditScenarioServer
    let kept: PhotoUID
    let source: PhotoUID
    let mode: Mode
    let gate: MemberCompoundReadGate
    private let lock = NSLock()
    private var armed = false
    private var held = false
    private var readHeld = false
    private var sawActive = false
    private var freshReads = 0
    private var recovered = false

    init(
        base: EditScenarioServer, kept: PhotoUID, source: PhotoUID, mode: Mode, gate: MemberCompoundReadGate
    ) {
        self.base = base
        self.kept = kept
        self.source = source
        self.mode = mode
        self.gate = gate
    }
    var freshVisibilityReads: Int { lock.withLock { freshReads } }
    func arm() { lock.withLock { armed = true } }
    func recoverTransientFailure() { lock.withLock { recovered = true } }
    var sawPositiveActiveRead: Bool { lock.withLock { sawActive } }
    var didReadHeldCompound: Bool { lock.withLock { readHeld } }

    func linkVisibility(of linkIDs: [String]) async throws -> [String: RemoteLinkVisibility] {
        var visibility = try await base.linkVisibility(of: linkIDs)
        let afterFailure = lock.withLock {
            if armed, !held, visibility[kept.nodeID]?.isActiveMain == true,
                visibility[kept.nodeID]?.hasExplicitPhotoState == true,
                visibility[source.nodeID]?.isActiveMain == true,
                visibility[source.nodeID]?.hasExplicitPhotoState == true
            {
                sawActive = true
            }
            let after = armed && readHeld
            if after { freshReads += 1 }
            return after
        }
        if afterFailure, mode == .freshReadError, !lock.withLock({ recovered }) {
            throw URLError(.timedOut)
        }
        if afterFailure, mode == .freshReadCancellation { throw CancellationError() }
        if afterFailure, mode == .keeperUnknown, var keeper = visibility[kept.nodeID] {
            keeper.hasExplicitPhotoState = false
            visibility[kept.nodeID] = keeper
        }
        if afterFailure, mode == .keeperMissing { visibility[kept.nodeID] = nil }
        if afterFailure, mode == .keeperRelated {
            visibility[kept.nodeID] = RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: source.nodeID, hasExplicitPhotoState: true)
        }
        if afterFailure, linkIDs.contains(source.nodeID) {
            if mode == .unknownMissingEntry { visibility[source.nodeID] = nil }
            if mode == .unknownState {
                visibility[source.nodeID] = RemoteLinkVisibility(
                    isActive: false, mainPhotoLinkID: nil, hasExplicitPhotoState: false)
            }
        }
        return visibility
    }

    func compound(ofTrashedMainLink linkID: String) async throws -> UploadRemoteCompound? {
        try await base.compound(ofTrashedMainLink: linkID)
    }

    func compound(ofMainLink linkID: String) async throws -> UploadRemoteCompound? {
        let shouldHold = lock.withLock {
            guard armed, linkID == source.nodeID, !held else { return false }
            held = true
            return true
        }
        if shouldHold { await gate.pass() }
        let actual = try await base.compound(ofMainLink: linkID)
        let intercept = lock.withLock {
            guard armed, !recovered, linkID == source.nodeID else { return false }
            readHeld = true
            return true
        }
        if intercept, mode == .wrongHash, let actual {
            return UploadRemoteCompound(
                main: .init(
                    linkID: actual.main.linkID, contentHash: "wrong-content-hash",
                    nameHash: actual.main.nameHash, mimeType: actual.main.mimeType),
                related: actual.related, tags: actual.tags, externalIdentifier: actual.externalIdentifier,
                captureDate: actual.captureDate, modificationDate: actual.modificationDate)
        }
        if intercept, mode != .concurrentTrash && mode != .keeperUnknown {
            return nil
        }
        return actual
    }

    func nameHash(forCorrectedName name: String) async throws -> String {
        try await base.nameHash(forCorrectedName: name)
    }
    func nameHashes(forCorrectedNames names: [String]) async throws -> [String] {
        try await base.nameHashes(forCorrectedNames: names)
    }
    func contentHash(forSHA1Hex value: String) async throws -> String { try await base.contentHash(forSHA1Hex: value) }
    func findDuplicates(nameHashes: [String]) async throws -> [RemotePhotoDuplicate] {
        try await base.findDuplicates(nameHashes: nameHashes)
    }
    func findExactActiveDuplicates(correctedName: String, sha1Digest: Data) async throws -> [PhotoUID] {
        try await base.findExactActiveDuplicates(correctedName: correctedName, sha1Digest: sha1Digest)
    }
    func findDuplicate(contentHash: String) async throws -> RemotePhotoDuplicate? {
        try await base.findDuplicate(contentHash: contentHash)
    }
    func findDuplicates(contentHash: String, limit: Int) async throws -> [RemotePhotoDuplicate] {
        try await base.findDuplicates(contentHash: contentHash, limit: limit)
    }
    func relatedPhotoLinkIDs(ofMainLinkID linkID: String) async throws -> Set<String> {
        try await base.relatedPhotoLinkIDs(ofMainLinkID: linkID)
    }
    func linkStateSnapshot(of linkIDs: [String]) async throws -> UploadLinkStateSnapshot {
        try await base.linkStateSnapshot(of: linkIDs)
    }
    func activeMainLinkIDs(
        forExternalIdentifier identifier: String
    ) async throws -> (links: Set<String>, complete: Bool) {
        try await base.activeMainLinkIDs(forExternalIdentifier: identifier)
    }
    func replacingMainLinkIDs(ofReplacedLink linkID: String) async throws -> (links: Set<String>, complete: Bool) {
        try await base.replacingMainLinkIDs(ofReplacedLink: linkID)
    }
    func externalIdentifier(ofMainLink linkID: String) async throws -> (identifier: String?, complete: Bool) {
        try await base.externalIdentifier(ofMainLink: linkID)
    }
    func replacedLinkIDs(ofReplacingMain linkID: String) async throws -> (links: Set<String>, complete: Bool) {
        try await base.replacedLinkIDs(ofReplacingMain: linkID)
    }
    func prepareRemoteIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws {
        try await base.prepareRemoteIndex(progress: progress)
    }
    func remoteContentIndexHealth() async throws -> UploadRemoteContentIndexHealth {
        try await base.remoteContentIndexHealth()
    }
    func findRemoteAssetProofs(
        for identities: [UploadBackupExternalIdentity]
    ) async throws -> [UploadBackupExternalIdentity: UploadRemoteAssetIndexRecord] {
        try await base.findRemoteAssetProofs(for: identities)
    }
    func invalidateCachedRemoteState() async { await base.invalidateCachedRemoteState() }
    func remoteMainsChangedHere() async { await base.remoteMainsChangedHere() }
    func recordUploaded(contentHash: String, remoteLinkID: String) async {
        await base.recordUploaded(contentHash: contentHash, remoteLinkID: remoteLinkID)
    }
    func hashKeyEpoch() async throws -> String { try await base.hashKeyEpoch() }
}

/// The timeout is a setup bound only. It always releases the test's held reader before the caller joins it.
private actor MemberCompoundReadGate {
    private let arrival = XCTestExpectation(description: "Member compound read after active visibility")
    private var openState = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func pass() async {
        arrival.fulfill()
        guard !openState else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func waitForArrival() async -> Bool {
        let result = await XCTWaiter.fulfillment(of: [arrival], timeout: 5)
        if result != .completed { release() }
        XCTAssertEqual(result, .completed, "The production merge must reach the held compound boundary")
        return result == .completed
    }
    nonisolated func open() { Task { await self.release() } }
    private func release() {
        openState = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
