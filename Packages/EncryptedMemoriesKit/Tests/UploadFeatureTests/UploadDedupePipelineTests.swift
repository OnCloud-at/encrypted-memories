import Foundation
import PhotosCore
import SQLiteTestSupport
import XCTest

@testable import UploadCore

/// In-memory `UploadIdentityStore`.
final class FakeIdentityStore: UploadIdentityStore, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [UploadSourceIdentity: UploadIdentityRecord] = [:]
    private var failNextWrite = false
    var onUpsert: (@Sendable (UploadIdentityRecord) -> Void)?
    var onForget: (@Sendable () -> Void)?

    func rejectNextUpsert() {
        lock.withLock { failNextWrite = true }
    }

    func record(for source: UploadSourceIdentity) -> UploadIdentityRecord? {
        lock.withLock { rows[source] }
    }

    /// Oldest row first, so a test controls which row the pipeline sees first.
    func trustedRecords(contentHash: String, hashKeyEpoch: String, limit: Int) -> [UploadIdentityRecord] {
        lock.withLock {
            let trusted = rows.values.filter { row in
                row.contentHash == contentHash
                    && row.hashKeyEpoch == hashKeyEpoch
                    && row.remoteLinkID != nil
                    && (row.outcome == UploadIdentityManifestStore.Outcome.uploaded.rawValue
                        || row.outcome == UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)
            }
            return Array(trusted.sorted { $0.updatedAt < $1.updatedAt }.prefix(limit))
        }
    }

    private(set) var ownershipReads: [Set<String>] = []

    func sources(withRemoteLinkID linkID: String) -> [UploadSourceIdentity]? {
        sources(withRemoteLinkIDs: [linkID])?[linkID]
    }

    func sources(withRemoteLinkIDs linkIDs: Set<String>, in volumeID: String?) -> [String: [UploadSourceIdentity]]? {
        lock.withLock {
            ownershipReads.append(linkIDs)
            var owners = Dictionary(uniqueKeysWithValues: linkIDs.map { ($0, [UploadSourceIdentity]()) })
            for row in rows.values where row.provesUpload {
                if let id = row.remoteLinkID, linkIDs.contains(id) { owners[id]?.append(row.source) }
            }
            return owners
        }
    }

    private var failNextForget = false

    func rejectNextForget() {
        lock.withLock { failNextForget = true }
    }

    @discardableResult
    func forgetRemoteLinks(_ linkIDs: Set<String>, of owner: UploadSourceIdentity, in volumeID: String?) -> Bool {
        let forgotten = lock.withLock {
            if failNextForget {
                failNextForget = false
                return false
            }
            for (source, row) in rows
            where source.kind == owner.kind && source.identifier == owner.identifier
                && row.remoteLinkID.map(linkIDs.contains) == true
            {
                var forgotten = row
                forgotten.remoteVolumeID = nil
                forgotten.remoteLinkID = nil
                forgotten.outcome = nil
                rows[source] = forgotten
            }
            return true
        }
        if forgotten { onForget?() }
        return forgotten
    }

    func restoreForgottenRemoteLink(_ record: UploadIdentityRecord) -> Bool {
        lock.withLock {
            var forgotten = record
            forgotten.remoteLinkID = nil
            forgotten.remoteVolumeID = nil
            forgotten.outcome = nil
            guard rows[record.source] == forgotten else { return false }
            rows[record.source] = record
            return true
        }
    }

    @discardableResult
    func upsert(_ record: UploadIdentityRecord) -> Bool {
        onUpsert?(record)
        return lock.withLock {
            if failNextWrite {
                failNextWrite = false
                return false
            }
            rows[record.source] = record
            return true
        }
    }
}

/// Deterministic hasher: digest derived from the file path (or an explicit per-path content
/// seed, so tests can make different paths carry identical content); counts invocations to
/// prove cache hits never rehash.
final class FakeHasher: UploadHashing, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var hashCount = 0
    var delay: Duration?
    /// path to content seed. Paths sharing a seed hash identically (simulated identical bytes).
    var contentSeeds: [String: String] = [:]

    func sha1(of descriptor: UploadResourceDescriptor) async throws -> Data {
        lock.withLock { hashCount += 1 }
        if let delay {
            try await Task.sleep(for: delay)
        }
        try Task.checkCancellation()
        let path = descriptor.fileURL.path
        return Self.digest(ofSeed: lock.withLock { contentSeeds[path] } ?? path)
    }

    /// The digest of a content seed; without a seed of its own, a file's seed is its path.
    static func digest(ofSeed seed: String) -> Data {
        var digest = Data(repeating: 0, count: 20)
        for (i, byte) in seed.utf8.enumerated() {
            digest[i % 20] ^= byte
        }
        return digest
    }
}

/// Scripted duplicate checker: nameHash = "nh(<name>)", contentHash = "ch(<sha1>)"; canned remote
/// items keyed by name hash; records every findDuplicates batch.
final class FakeChecker: UploadDuplicateChecking, @unchecked Sendable {
    func ownPhotosVolumeID() async throws -> String { "vol" }
    private let lock = NSLock()
    var epoch = "epoch-1"
    var epochError: (any Error)?
    var nameHashesError: (any Error)?
    var onEpochLookup: (@Sendable () -> Void)?
    var onContentLookup: (@Sendable () -> Void)?
    var remoteItemsByNameHash: [String: [RemotePhotoDuplicate]] = [:]
    var remoteItemsByContentHash: [String: RemotePhotoDuplicate] = [:]
    var exactActiveDuplicates: [PhotoUID] = []
    var onExactLookup: (@Sendable () -> Void)?
    var findError: Error?
    var contentFindError: Error?
    /// What the account-wide content index reports to the backup screen.
    var contentIndexHealth: UploadRemoteContentIndexHealth = .complete(indexedCount: 0)
    /// Makes the next index preparations fail, for example with a cancellation.
    var prepareRemoteIndexError: Error?
    private(set) var findBatches: [[String]] = []
    private var notNeededSignals = 0
    /// How often the backup reported that it ended a pass without preparing the index.
    var remoteIndexPreparationNotNeededCount: Int { lock.withLock { notNeededSignals } }

    func remoteIndexPreparationNotNeeded() async {
        lock.withLock { notNeededSignals += 1 }
    }
    /// Active remote compounds that Proton's metadata proves for a source identity.
    var remoteAssetProofs: [UploadBackupExternalIdentity: UploadRemoteAssetIndexRecord] = [:]

    func findRemoteAssetProofs(
        for identities: [UploadBackupExternalIdentity]
    ) async throws -> [UploadBackupExternalIdentity: UploadRemoteAssetIndexRecord] {
        lock.withLock { remoteAssetProofs.filter { identities.contains($0.key) } }
    }
    private(set) var nameHashCalls = 0
    private var invalidationCount = 0
    private var nameLookupAttempts = 0
    var nameLookupAttemptCount: Int { lock.withLock { nameLookupAttempts } }
    private var contentFindCount = 0
    private var exactFindCount = 0
    var onNameLookup: (@Sendable ([String]) -> Void)?
    var nameLookupGate: (@Sendable () async -> Void)?
    var exactLookupGate: (@Sendable () async -> Void)?
    var deletionMetadata = UploadLinkStateSnapshot(states: [:], complete: false)
    var onBackupProofLookup: (@Sendable ([String]) -> Void)?
    var onBackupSnapshotLookup: (@Sendable ([String]) -> Void)?

    func backupProofLinkStateSnapshot(of linkIDs: [String]) async throws -> UploadLinkStateSnapshot {
        onBackupSnapshotLookup?(linkIDs)
        return try await linkStateSnapshot(of: linkIDs)
    }

    func backupProofLinkVisibility(of linkIDs: [String]) async throws -> [String: RemoteLinkVisibility] {
        onBackupProofLookup?(linkIDs)
        return try await linkVisibility(of: linkIDs)
    }

    func linkStateSnapshot(of linkIDs: [String]) async throws -> UploadLinkStateSnapshot { deletionMetadata }

    func nameHash(forCorrectedName name: String) async throws -> String {
        lock.withLock { nameHashCalls += 1 }
        return "nh(\(name))"
    }

    func contentHash(forSHA1Hex sha1Hex: String) async throws -> String {
        "ch(\(sha1Hex))"
    }

    func findDuplicates(nameHashes: [String]) async throws -> [RemotePhotoDuplicate] {
        lock.withLock { nameLookupAttempts += 1 }
        await nameLookupGate?()
        if let findError { throw findError }
        onNameLookup?(nameHashes)
        return lock.withLock {
            findBatches.append(nameHashes)
            return nameHashes.flatMap { hash in remoteItemsByNameHash[hash] ?? [] }
        }
    }

    func findDuplicate(contentHash: String) async throws -> RemotePhotoDuplicate? {
        onContentLookup?()
        return lock.withLock {
            contentFindCount += 1
            return remoteItemsByContentHash[contentHash]
        }
    }

    /// Several indexed links per content hash, in this order. Without an entry, the single row above answers.
    var contentMatchesByContentHash: [String: [RemotePhotoDuplicate]] = [:]

    func findDuplicates(contentHash: String, limit: Int) async throws -> [RemotePhotoDuplicate] {
        if let contentFindError { throw contentFindError }
        return lock.withLock {
            contentFindCount += 1
            let single = remoteItemsByContentHash[contentHash].map { [$0] } ?? []
            return Array((contentMatchesByContentHash[contentHash] ?? single).prefix(limit))
        }
    }

    var relatedLinkIDsByMainLinkID: [String: Set<String>] = [:]
    /// Answers like the server from state outside the checker, for example the uploads a test made.
    var relatedLinkIDsProvider: (@Sendable (String) -> Set<String>)?
    /// Fails every related-files lookup, like a server that does not answer.
    var relatedLookupError: Error?
    /// Runs inside every related-files lookup, so a test can hold the caller there.
    var relatedLookupGate: (@Sendable () async -> Void)?

    /// The main photos whose related files a caller asked for, in order.
    private(set) var relatedLookups: [String] = []
    /// Compounds by main link. Other links have none.
    var compoundsByMainLinkID: [String: UploadRemoteCompound] = [:]
    /// Compounds whose related files are partly in the trash: only `libraryCompound` answers for them.
    var partlyTrashedCompounds: [String: UploadRemoteCompound] = [:]
    /// Answers for other links like the server from state outside the checker, for example the uploads a test made.
    var compoundProvider: (@Sendable (String) -> UploadRemoteCompound?)?
    var externalMainLinks: [String: (links: Set<String>, complete: Bool)] = [:]
    var replacedLinks: [String: (links: Set<String>, complete: Bool)] = [:]
    var replacingLinks: [String: (links: Set<String>, complete: Bool)] = [:]
    func activeMainLinkIDs(
        forExternalIdentifier identifier: String
    ) async throws -> (links: Set<String>, complete: Bool) {
        externalMainLinks[identifier] ?? ([], false)
    }
    func replacedLinkIDs(ofReplacingMain linkID: String) async throws -> (links: Set<String>, complete: Bool) {
        replacedLinks[linkID] ?? ([], false)
    }
    func replacingMainLinkIDs(ofReplacedLink linkID: String) async throws -> (links: Set<String>, complete: Bool) {
        replacingLinks[linkID] ?? ([], false)
    }
    /// Errors that the next compound reads of a main link throw, one per read.
    var compoundErrorsByMainLinkID: [String: [Error]] = [:]
    /// Runs before a compound read can fail.
    var onCompoundRead: (@Sendable (String) -> Void)?

    func editCompounds(earlier: String?, replacement: String, own: Bool) async throws -> [String: UploadRemoteCompound]
    {
        var pair: [String: UploadRemoteCompound] = [:]
        if let earlier {
            pair[earlier] =
                own ? try await libraryCompound(ofMainLink: earlier) : try await compound(ofMainLink: earlier)
        }
        pair[replacement] = try await libraryCompound(ofMainLink: replacement)
        return pair
    }

    private func libraryCompound(ofMainLink linkID: String) async throws -> UploadRemoteCompound? {
        if let compound = lock.withLock({ partlyTrashedCompounds[linkID] }) { return compound }
        return try await compound(ofMainLink: linkID)
    }

    func compound(ofMainLink linkID: String) async throws -> UploadRemoteCompound? {
        lock.withLock { onCompoundRead }?(linkID)
        return try lock.withLock {
            if let error = compoundErrorsByMainLinkID[linkID]?.first {
                compoundErrorsByMainLinkID[linkID]?.removeFirst()
                throw error
            }
            return compoundsByMainLinkID[linkID] ?? compoundProvider?(linkID)
        }
    }

    func relatedPhotoLinkIDs(ofMainLinkID mainLinkID: String) async throws -> Set<String> {
        lock.withLock { relatedLookups.append(mainLinkID) }
        if let gate = lock.withLock({ relatedLookupGate }) { await gate() }
        if let error = lock.withLock({ relatedLookupError }) { throw error }
        let provided = lock.withLock { relatedLinkIDsProvider }?(mainLinkID) ?? []
        return lock.withLock { relatedLinkIDsByMainLinkID[mainLinkID] ?? [] }.union(provided)
    }

    /// Explicit answers. Other links derive from the rows above.
    var linkVisibilityByID: [String: RemoteLinkVisibility?] = [:]
    /// Answers activity from the same state that another fake of the test holds, so both agree like one server.
    var linkActivityProvider: (@Sendable (String) -> Bool)?
    var committedVisibility: (@Sendable (String) -> RemoteLinkVisibility?)?
    var linkVisibilityError: Error?
    var onVisibilityLookup: (@Sendable () -> Void)?
    var visibilityLookupGate: (@Sendable () async -> Void)?
    /// The iCloud identifier of each main link for the lineage reads. A link without an entry answers incomplete,
    /// like the default of the protocol.
    var externalIdentifierByMainLinkID: [String: String] = [:]

    func externalIdentifier(ofMainLink linkID: String) async throws -> (identifier: String?, complete: Bool) {
        lock.withLock { externalIdentifierByMainLinkID[linkID].map { ($0, true) } ?? (nil, false) }
    }
    private var visibilityReadCount = 0

    func remoteContentIndexHealth() async throws -> UploadRemoteContentIndexHealth {
        lock.withLock { contentIndexHealth }
    }

    func prepareRemoteIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws {
        if let failure = lock.withLock({ prepareRemoteIndexError }) { throw failure }
        await progress(.init(phase: .ready))
    }

    func linkVisibility(of linkIDs: [String]) async throws -> [String: RemoteLinkVisibility] {
        onVisibilityLookup?()
        await visibilityLookupGate?()
        let failure = lock.withLock {
            visibilityReadCount += 1
            return linkVisibilityError
        }
        if let failure { throw failure }
        let provider = lock.withLock { relatedLinkIDsProvider }
        let activity = lock.withLock { linkActivityProvider }
        // The provider answers per main photo, so it can name the main only among the links asked about.
        let provided = Dictionary(uniqueKeysWithValues: Set(linkIDs).map { ($0, provider?($0) ?? []) })
        return lock.withLock {
            let rows =
                remoteItemsByNameHash.values.flatMap { $0 } + remoteItemsByContentHash.values
                + contentMatchesByContentHash.values.flatMap { $0 }
            var result: [String: RemoteLinkVisibility] = [:]
            for linkID in linkIDs {
                if let explicit = linkVisibilityByID[linkID] {
                    result[linkID] = explicit
                    continue
                }
                let main =
                    relatedLinkIDsByMainLinkID.first { $0.value.contains(linkID) }?.key
                    ?? provided.first { $0.value.contains(linkID) }?.key
                if let activity {
                    result[linkID] = RemoteLinkVisibility(
                        isActive: activity(linkID),
                        mainPhotoLinkID: committedVisibility?(linkID)?.mainPhotoLinkID ?? main,
                        hasExplicitState: true)
                    continue
                }
                if let uploaded = committedVisibility?(linkID) {
                    result[linkID] = uploaded
                    continue
                }
                // A link without a row is one that the server no longer knows.
                guard let row = rows.first(where: { $0.linkID == linkID }), let state = row.linkState else {
                    continue
                }
                result[linkID] = RemoteLinkVisibility(
                    isActive: state == .active, mainPhotoLinkID: main, hasExplicitState: true,
                    trashTime: state == .trashed ? 1 : nil, isExplicitDraft: state == .draft)
            }
            return result
        }
    }

    func findExactActiveDuplicates(correctedName: String, sha1Digest: Data) async -> [PhotoUID] {
        await exactLookupGate?()
        onExactLookup?()
        return lock.withLock {
            exactFindCount += 1
            return exactActiveDuplicates
        }
    }

    func invalidateCachedRemoteState() async {
        lock.withLock { invalidationCount += 1 }
    }

    func recordUploaded(contentHash: String, remoteLinkID: String) async {
        lock.withLock {
            remoteItemsByContentHash[contentHash] = RemotePhotoDuplicate(
                nameHash: "",
                contentHash: contentHash,
                linkState: .active,
                linkID: remoteLinkID
            )
        }
    }

    func hashKeyEpoch() async throws -> String {
        onEpochLookup?()
        if let epochError { throw epochError }
        return epoch
    }

    func nameHashes(forCorrectedNames names: [String]) async throws -> [String] {
        if let nameHashesError { throw nameHashesError }
        var hashes: [String] = []
        for name in names { hashes.append(try await nameHash(forCorrectedName: name)) }
        return hashes
    }

    var findCallCount: Int { lock.withLock { findBatches.count } }
    var invalidateCallCount: Int { lock.withLock { invalidationCount } }
    var contentFindCallCount: Int { lock.withLock { contentFindCount } }
    var exactFindCallCount: Int { lock.withLock { exactFindCount } }
    var linkVisibilityCallCount: Int { lock.withLock { visibilityReadCount } }
}

final class UploadDedupePipelineTests: XCTestCase {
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

    func testThePipelineHandsTheEndOfAPassWithoutAnIndexBuildToItsChecker() async {
        await pipeline.remoteIndexPreparationNotNeeded()
        XCTAssertEqual(checker.remoteIndexPreparationNotNeededCount, 1)
    }

    private func descriptor(
        path: String = "/photos/IMG_1.HEIC",
        filename: String? = nil,
        size: Int64 = 1000,
        mtime: TimeInterval = 1_700_000_000,
        digest: Data? = nil
    ) -> UploadResourceDescriptor {
        UploadResourceDescriptor(
            source: .file(URL(fileURLWithPath: path)),
            fileURL: URL(fileURLWithPath: path),
            filename: filename ?? (path as NSString).lastPathComponent,
            fileSize: size,
            modificationDate: Date(timeIntervalSince1970: mtime),
            precomputedSHA1Digest: digest
        )
    }

    /// The sha1 hex FakeHasher yields for a given content seed (or path when unseeded).
    private func fakeSHA1Hex(seed: String) -> String {
        var digest = Data(repeating: 0, count: 20)
        for (i, byte) in seed.utf8.enumerated() { digest[i % 20] ^= byte }
        return UploadContentSHA1.hexString(digest: digest)
    }

    func testSameContentUnderNewSourceAdoptsManifestAfterCheckingNameState() async throws {
        hasher.contentSeeds["/sync1/IMG_1.HEIC"] = "shared-bytes"
        hasher.contentSeeds["/sync2/renamed.HEIC"] = "shared-bytes"

        let original = descriptor(path: "/sync1/IMG_1.HEIC")
        let resolvedOriginal = try await pipeline.resolve(original)
        XCTAssertEqual(resolvedOriginal.decision, .upload)
        try await pipeline.recordUploaded(
            original, identity: resolvedOriginal.identity,
            remoteVolumeID: "vol", remoteLinkID: "link-a")
        let findsAfterOriginal = checker.findCallCount

        // Copied file: different path and different filename, identical bytes.
        let copy = descriptor(path: "/sync2/renamed.HEIC")
        let resolvedCopy = try await pipeline.resolve(copy)

        XCTAssertEqual(resolvedCopy.decision, .skip(.knownFromManifest, remoteLinkID: "link-a"))
        XCTAssertEqual(
            checker.findCallCount, findsAfterOriginal + 1,
            "explicit matching trash must be checked before cross-source cached adoption")
        let copyRow = store.record(for: copy.source)
        XCTAssertEqual(copyRow?.outcome, UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)
        XCTAssertEqual(
            copyRow?.remoteLinkID, "link-a",
            "the copy source must adopt the original's remote link for future fast-path hits")
    }

    func testANewSourceDoesNotAdoptACachedLinkRemovedDuringItsNameLookup() async throws {
        let digest = Data(repeating: 7, count: 20)
        let original = descriptor(path: "/other/original.heic", digest: digest)
        let first = try await pipeline.resolve(original)
        try await pipeline.recordUploaded(original, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "a")
        checker.onNameLookup = { [checker] _ in checker?.linkVisibilityByID["a"] = .some(nil) }
        let copy = descriptor(digest: digest).withBackupRevision(.init(rawValue: 1))

        do {
            let result = try await pipeline.resolve(copy)
            XCTFail("Expected a retry after the remote copy disappeared, got \(result.decision)")
        } catch UploadError.internalFailure(.remoteCopyNotFinal) {}
        XCTAssertNil(store.record(for: copy.source)?.remoteLinkID)
    }

    func testCachedActiveCopyCannotHideExplicitTrashForANewSourceWithOrWithoutPrime() async throws {
        for primed in [false, true] {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let digest = Data(repeating: 7, count: 20)
            let active = descriptor(path: "/other/active.HEIC", digest: digest)
            let first = try await localPipeline.resolve(active)
            try await localPipeline.recordUploaded(
                active, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "active")
            let copy = descriptor(digest: digest)
            localChecker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
                .init(
                    nameHash: "nh(IMG_1.HEIC)", contentHash: first.identity.contentHash, linkState: .trashed,
                    linkID: "trash")
            ]
            if primed { await localPipeline.prime([copy]) }
            let result = try await localPipeline.resolve(copy)
            XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "trash"))
            XCTAssertEqual(localStore.record(for: copy.source)?.remoteLinkID, "trash")
            XCTAssertFalse(try XCTUnwrap(localStore.record(for: copy.source)).provesUpload)
        }
    }

    func testFailedNameProbeAdoptsNoTrustedActiveCopyAndCancellationPropagates() async throws {
        let errors: [any Error] = [
            UploadError.backend("unavailable"), URLError(.cancelled), UploadError.cancelled,
            UploadError.transport(code: URLError.cancelled.rawValue, message: "cancelled"),
        ]
        for (index, error) in errors.enumerated() {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let digest = Data(repeating: 7, count: 20)
            let active = descriptor(path: "/other/active.HEIC", digest: digest)
            let first = try await localPipeline.resolve(active)
            try await localPipeline.recordUploaded(
                active, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "active")
            localChecker.findError = error
            let attempts = localChecker.nameLookupAttemptCount
            let copy = descriptor(digest: digest)
            do {
                let result = try await localPipeline.resolve(copy)
                XCTFail("a failed name check can neither adopt nor upload: \(result.decision)")
            } catch {
                if index == 0 {
                    XCTAssertEqual(error as? UploadError, .backend("unavailable"))
                } else {
                    XCTAssertTrue(UploadError.isCancellation(error), "\(error)")
                }
                XCTAssertFalse(Task.isCancelled)
            }
            XCTAssertNil(localStore.record(for: copy.source)?.remoteLinkID, "nothing proves this copy yet")
            // An ordinary failure checks the name once more, as an uncached source does; a cancellation stops.
            XCTAssertEqual(localChecker.nameLookupAttemptCount, attempts + (index == 0 ? 2 : 1))
        }
    }

    func testAFailedNameCheckCannotHideTheTrashOfTheSameNameBehindACachedActiveCopy() async throws {
        let digest = Data(repeating: 7, count: 20)
        let active = descriptor(path: "/other/active.HEIC", digest: digest)
        let first = try await pipeline.resolve(active)
        try await pipeline.recordUploaded(
            active, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "active")
        let copy = descriptor(digest: digest)
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            .init(
                nameHash: "nh(IMG_1.HEIC)", contentHash: first.identity.contentHash, linkState: .trashed,
                linkID: "trash")
        ]
        // The first name check fails; the next one answers.
        let lookups = Restore829ReadCount()
        checker.nameLookupGate = { [weak checker = self.checker] in
            checker?.findError = lookups.next() == 1 ? UploadError.backend("unavailable") : nil
        }

        let result = try await pipeline.resolve(copy)

        XCTAssertEqual(
            result.decision, .skip(.trashedDuplicate, remoteLinkID: "trash"),
            "the person deleted this photo in Proton; another source's active copy must not count as its backup")
        XCTAssertEqual(store.record(for: copy.source)?.remoteLinkID, "trash")
        XCTAssertFalse(try XCTUnwrap(store.record(for: copy.source)).provesUpload)
    }

    func testKnownTrashCannotAdoptCachedActiveProofWhenNameEvidenceFails() async throws {
        let digest = Data(repeating: 7, count: 20)
        let active = descriptor(path: "/other/active.HEIC", digest: digest)
        let first = try await pipeline.resolve(active)
        try await pipeline.recordUploaded(
            active, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "active")
        let copy = descriptor(digest: digest)
        var knownTrash = try XCTUnwrap(store.record(for: active.source))
        knownTrash.source = copy.source
        knownTrash.filename = copy.filename
        knownTrash.correctedName = copy.filename
        knownTrash.nameHash = "nh(IMG_1.HEIC)"
        knownTrash.remoteLinkID = "trash"
        knownTrash.outcome = "duplicateTrashed"
        XCTAssertTrue(store.upsert(knownTrash))
        checker.findError = UploadError.backend("unavailable")
        do {
            _ = try await pipeline.resolve(copy)
            XCTFail("failed evidence cannot clear an exact known deletion through another cached source")
        } catch {
            XCTAssertEqual(error as? UploadError, .backend("unavailable"))
        }
        XCTAssertEqual(store.record(for: copy.source)?.remoteLinkID, "trash")
        XCTAssertFalse(try XCTUnwrap(store.record(for: copy.source)).provesUpload)
    }

    private var transportCancellations: [any Error] {
        [
            CancellationError(), URLError(.cancelled), UploadError.cancelled,
            UploadError.transport(code: URLError.cancelled.rawValue, message: "cancelled"),
        ]
    }

    func testKnownTrashNameCancellationDoesNotRunPositiveSDKFallbackAndReleasesClaims() async throws {
        for failure in transportCancellations {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let d = descriptor(digest: Data(repeating: 7, count: 20))
            let initial = try await localPipeline.resolve(d)
            await localPipeline.uploadDidFail(d)
            var trash = try XCTUnwrap(localStore.record(for: d.source))
            trash.remoteLinkID = "trash"
            trash.outcome = "duplicateTrashed"
            XCTAssertTrue(localStore.upsert(trash))
            localChecker.findError = failure
            localChecker.exactActiveDuplicates = [PhotoUID(volumeID: "vol", nodeID: "active")]
            do {
                let result = try await localPipeline.resolve(d)
                XCTFail("cancelled known-trash lookup cannot settle through SDK fallback: \(result.decision)")
            } catch {
                XCTAssertTrue(UploadError.isCancellation(error))
                XCTAssertFalse(Task.isCancelled)
            }
            XCTAssertEqual(localChecker.exactFindCallCount, 0, "cancellation must precede the positive SDK fallback")
            XCTAssertEqual(localStore.record(for: d.source)?.remoteLinkID, "trash")
            XCTAssertFalse(try XCTUnwrap(localStore.record(for: d.source)).provesUpload)

            // No external uploadDidFail call may be needed to release either owned claim after the throw.
            localChecker.findError = nil
            let finished = expectation(description: "retry obtains released content and name claims")
            let retry = Task {
                let result = try await localPipeline.resolve(d)
                finished.fulfill()
                return result
            }
            await fulfillment(of: [finished], timeout: 2)
            await localPipeline.uploadDidFail(d)  // Unblock a broken implementation after the assertion.
            let retried = try await retry.value
            XCTAssertEqual(retried.identity, initial.identity)
            XCTAssertEqual(retried.decision, .skip(.deletedRemotely, remoteLinkID: "trash"))
        }
    }

    func testCachedRoleCancellationCannotBecomeTrustedAdoption() async throws {
        for failure in transportCancellations {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let digest = Data(repeating: 7, count: 20)
            let active = descriptor(path: "/other/active.HEIC", digest: digest)
            let first = try await localPipeline.resolve(active)
            try await localPipeline.recordUploaded(
                active, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "active")
            localChecker.linkVisibilityError = failure
            let copy = descriptor(digest: digest)
            let nameReads = localChecker.nameLookupAttemptCount
            do {
                let result = try await localPipeline.resolve(copy)
                XCTFail("cancelled role read cannot become trusted adoption: \(result.decision)")
            } catch {
                XCTAssertTrue(UploadError.isCancellation(error))
                XCTAssertFalse(Task.isCancelled)
            }
            XCTAssertEqual(localChecker.linkVisibilityCallCount, 1)
            XCTAssertEqual(localChecker.nameLookupAttemptCount, nameReads, "cancellation must stop before name probe")
            XCTAssertFalse(try XCTUnwrap(localStore.record(for: copy.source)).provesUpload)
        }
    }

    func testSuccessfulAwaitedReadsCannotSettleACancelledCaller() async throws {
        for route in [
            "epoch", "candidate-role", "fallback-role", "revalidation-name", "revalidation-content", "omission",
        ] {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let d = descriptor(digest: Data(repeating: 7, count: 20))
            let first = try await localPipeline.resolve(d)
            await localPipeline.uploadDidFail(d)
            if route != "candidate-role" && route != "fallback-role" {
                try await localPipeline.recordUploaded(
                    d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "prior")
            }
            await localPipeline.invalidateCachedRemoteState()
            switch route {
            case "omission": localChecker.onBackupSnapshotLookup = { _ in withUnsafeCurrentTask { $0?.cancel() } }
            case "epoch": localChecker.onEpochLookup = { withUnsafeCurrentTask { $0?.cancel() } }
            case "candidate-role":
                localChecker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
                    .init(
                        nameHash: "nh(IMG_1.HEIC)", contentHash: first.identity.contentHash, linkState: .active,
                        linkID: "active")
                ]
                localChecker.onVisibilityLookup = { withUnsafeCurrentTask { $0?.cancel() } }
            case "fallback-role":
                localChecker.findError = UploadError.backend("name unavailable")
                localChecker.exactActiveDuplicates = [PhotoUID(volumeID: "vol", nodeID: "active")]
                localChecker.onVisibilityLookup = { withUnsafeCurrentTask { $0?.cancel() } }
            case "revalidation-name":
                localChecker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
                    .init(
                        nameHash: "nh(IMG_1.HEIC)", contentHash: first.identity.contentHash, linkState: .active,
                        linkID: "active")
                ]
                localChecker.onNameLookup = { _ in withUnsafeCurrentTask { $0?.cancel() } }
            default: localChecker.onContentLookup = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let before = localStore.record(for: d.source)
            let task = Task {
                if route.hasPrefix("revalidation") { return try await localPipeline.revalidateKnownRemote(d) }
                if route == "omission" {
                    _ = try await localPipeline.remoteCommitObsolescence(
                        linkID: "omitted", expectedMainLinkID: nil, isSecondary: false)
                    return nil
                }
                return try await localPipeline.resolve(d).decision
            }
            do {
                _ = try await task.value
                XCTFail("\(route) success must not bypass caller cancellation")
            } catch is CancellationError {}
            XCTAssertEqual(localStore.record(for: d.source)?.remoteLinkID, before?.remoteLinkID)
            XCTAssertEqual(localStore.record(for: d.source)?.outcome, before?.outcome)
        }
    }

    func testCancellationDuringBurstCandidatesPreventsAnotherContentLookup() async throws {
        let url = URL(fileURLWithPath: "/burst/IMG_1.HEIC")
        let frame = UploadResourceDescriptor(
            source: .file(url, resource: .burstMember(ordinal: 1)), fileURL: url, filename: "IMG_1.HEIC",
            fileSize: 1000, modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            precomputedSHA1Digest: Data(repeating: 7, count: 20), mainRemoteLinkID: "burst-main")
        let first = try await pipeline.resolve(frame)
        await pipeline.uploadDidFail(frame)
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            .init(
                nameHash: "nh(IMG_1.HEIC)", contentHash: first.identity.contentHash, linkState: .active,
                linkID: "another-frame")
        ]
        checker.relatedLinkIDsProvider = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        }
        await pipeline.invalidateCachedRemoteState()
        let contentReads = checker.contentFindCallCount
        let pipeline = try XCTUnwrap(self.pipeline)
        let task = Task { try await pipeline.resolve(frame) }
        do {
            _ = try await task.value
            XCTFail("a cancelled burst-candidate read must propagate cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(checker.relatedLookups, ["burst-main"])
        XCTAssertEqual(checker.contentFindCallCount, contentReads, "cancellation prevents another content request")
        XCTAssertFalse(store.record(for: frame.source)?.provesUpload == true)
    }

    func testCancelledContentAndNameWaitersFinishBeforeTheirOwnerSettles() async throws {
        for sameContent in [true, false] {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let owner = descriptor(path: "/owner/IMG_1.HEIC", digest: Data(repeating: 7, count: 20))
            let first = try await localPipeline.resolve(owner)
            XCTAssertEqual(first.decision, .upload)
            let copy = descriptor(
                path: sameContent ? "/copy/other.HEIC" : "/copy/IMG_1.HEIC",
                digest: Data(repeating: sameContent ? 7 : 8, count: 20))
            let entered = expectation(description: "waiter identity persisted")
            localStore.onUpsert = { row in if row.source == copy.source { entered.fulfill() } }
            let finished = expectation(description: "cancelled waiter finishes while owner is held")
            let waiter = Task {
                do {
                    _ = try await localPipeline.resolve(copy)
                    XCTFail("cancelled claim waiter must throw")
                } catch { XCTAssertTrue(error is CancellationError) }
                finished.fulfill()
            }
            await fulfillment(of: [entered], timeout: 2)
            // This actor turn runs after the resolver reaches its claim suspension.
            _ = await localPipeline.identityRecord(for: copy.source)
            waiter.cancel()
            await fulfillment(of: [finished], timeout: 2)
            localStore.onUpsert = nil
            await localPipeline.uploadDidFail(owner)  // Cleanup only after the cancellation assertion.
            await waiter.value
        }
    }

    func testCancellationDuringPositiveSDKFallbackCannotSettleResolveOrRevalidation() async throws {
        for (revalidating, hasActiveMatch) in [(false, false), (false, true), (true, false), (true, true)] {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let d = descriptor(digest: Data(repeating: 7, count: 20))
            let first = try await localPipeline.resolve(d)
            try await localPipeline.recordUploaded(
                d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "prior")
            if !revalidating {
                var trash = try XCTUnwrap(localStore.record(for: d.source))
                trash.outcome = "duplicateTrashed"
                XCTAssertTrue(localStore.upsert(trash))
                localChecker.findError = UploadError.backend("name unavailable")
            }
            let before = localStore.record(for: d.source)
            localChecker.exactActiveDuplicates =
                hasActiveMatch ? [PhotoUID(volumeID: "vol", nodeID: "active")] : []
            localChecker.onExactLookup = { withUnsafeCurrentTask { $0?.cancel() } }
            await localPipeline.invalidateCachedRemoteState()
            let task = Task {
                if revalidating { return try await localPipeline.revalidateKnownRemote(d) }
                return try await localPipeline.resolve(d).decision
            }
            do {
                _ = try await task.value
                XCTFail("cancellation during SDK fallback must propagate")
            } catch is CancellationError {}
            XCTAssertEqual(localChecker.exactFindCallCount, 1, "the test must reach the SDK fallback")
            XCTAssertEqual(localStore.record(for: d.source)?.remoteLinkID, before?.remoteLinkID)
            XCTAssertEqual(localStore.record(for: d.source)?.outcome, before?.outcome)
            if !revalidating {
                localChecker.onExactLookup = nil
                localChecker.findError = nil
                let finished = expectation(description: "post-SDK cancellation releases both claims")
                let retry = Task {
                    let result = try await localPipeline.resolve(d)
                    finished.fulfill()
                    return result
                }
                await fulfillment(of: [finished], timeout: 2)
                await localPipeline.uploadDidFail(d)
                let retried = try await retry.value
                XCTAssertEqual(retried.decision, .skip(.activeDuplicate, remoteLinkID: "prior"))
            }
        }
    }

    func testCancelledManifestFastPathDoesNotReturnAnActiveSettlement() async throws {
        let d = descriptor(digest: Data(repeating: 7, count: 20))
        let first = try await pipeline.resolve(d)
        try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "active")
        let pipeline = try XCTUnwrap(self.pipeline)
        checker.onEpochLookup = { XCTFail("a cancelled caller cannot admit another identity lookup") }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pipeline.resolve(d)
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled caller cannot settle through manifest fast path")
        } catch is CancellationError {}
    }

    func testPrimeCancellationAtEpochHashAndNameReadsCannotBeLost() async throws {
        for route in ["epoch", "hash", "name"] {
            for failure in transportCancellations {
                let localStore = FakeIdentityStore()
                let localChecker = FakeChecker()
                let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
                let d = descriptor(digest: Data(repeating: 7, count: 20))
                if route == "epoch" { localChecker.epochError = failure }
                if route == "hash" { localChecker.nameHashesError = failure }
                if route == "name" { localChecker.findError = failure }
                await localPipeline.prime([d])
                localChecker.epochError = nil
                localChecker.nameHashesError = nil
                localChecker.findError = nil
                do {
                    let result = try await localPipeline.resolve(d)
                    XCTFail("\(route) priming cancellation cannot authorize resolution: \(result.decision)")
                    await localPipeline.uploadDidFail(d)
                } catch {
                    XCTAssertTrue(UploadError.isCancellation(error))
                    XCTAssertFalse(Task.isCancelled)
                }
            }
        }
    }

    func testCancelledPrimeDoesNotCancelUnrelatedManualSources() async throws {
        for route in ["epoch", "hash", "name", "role", "stop"] {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let digest = Data(repeating: 7, count: 20)
            let batchSources = (0..<2).map {
                UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "photo-\($0)")
            }
            // Backup lookahead has no prepared bytes and uses queue metadata plus a placeholder URL.
            let lookahead = batchSources.map {
                UploadResourceDescriptor(
                    source: $0, fileURL: URL(fileURLWithPath: "/dev/null"), filename: "IMG_1.HEIC",
                    fileSize: 0, modificationDate: Date(timeIntervalSince1970: 1))
            }
            let failure = URLError(.cancelled)
            if route == "epoch" { localChecker.epochError = failure }
            if route == "hash" { localChecker.nameHashesError = failure }
            if route == "name" { localChecker.findError = failure }
            if route == "role" {
                localChecker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
                    .init(
                        nameHash: "nh(IMG_1.HEIC)", contentHash: "ch(twin)",
                        linkState: .active, linkID: "twin")
                ]
                localChecker.linkVisibilityError = failure
            }
            if route == "stop" {
                localChecker.onEpochLookup = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let priming = Task { await localPipeline.prime(lookahead) }
            await priming.value
            localChecker.epochError = nil
            localChecker.nameHashesError = nil
            localChecker.findError = nil
            localChecker.linkVisibilityError = nil
            localChecker.onEpochLookup = nil
            localChecker.remoteItemsByNameHash = [:]

            // Even the same name, bytes and identifier in the file namespace belong to another batch.
            let manual = UploadResourceDescriptor(
                source: .init(kind: .fileURL, identifier: batchSources[0].identifier),
                fileURL: URL(fileURLWithPath: "/manual/IMG_1.HEIC"), filename: "IMG_1.HEIC",
                fileSize: 1000, modificationDate: Date(timeIntervalSince1970: 2),
                precomputedSHA1Digest: digest)
            do {
                let result = try await localPipeline.resolve(manual)
                XCTAssertEqual(result.decision, .upload, route)
                try await localPipeline.recordUploaded(
                    manual, identity: result.identity, remoteVolumeID: "vol", remoteLinkID: "manual")
            } catch {
                XCTFail("\(route): an unrelated manual upload must not inherit prime cancellation: \(error)")
            }
            // Resolving another source must not consume the error owed to any primed source.
            for source in batchSources {
                let prepared = UploadResourceDescriptor(
                    source: source, fileURL: URL(fileURLWithPath: "/prepared/IMG_1.HEIC"),
                    filename: "IMG_1.HEIC", fileSize: 1000,
                    modificationDate: Date(timeIntervalSince1970: 2), precomputedSHA1Digest: digest)
                do {
                    let result = try await localPipeline.resolve(prepared)
                    XCTFail("\(route): the primed batch must retain its cancellation: \(result.decision)")
                    try await localPipeline.recordUploaded(
                        prepared, identity: result.identity, remoteVolumeID: "vol", remoteLinkID: "unexpected")
                } catch {
                    XCTAssertTrue(UploadError.isCancellation(error), route)
                }
            }
            XCTAssertFalse(Task.isCancelled)
        }
    }

    func testPrimedRoleCancellationIsDeferredToResolveUntilTheViewIsInvalidated() async throws {
        for failure in transportCancellations {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let digest = Data(repeating: 7, count: 20)
            let active = descriptor(path: "/other/active.HEIC", digest: digest)
            let first = try await localPipeline.resolve(active)
            try await localPipeline.recordUploaded(
                active, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "active")
            let copy = descriptor(digest: digest)
            localChecker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
                .init(
                    nameHash: "nh(IMG_1.HEIC)", contentHash: first.identity.contentHash,
                    linkState: .active, linkID: "active")
            ]
            localChecker.linkVisibilityError = failure
            await localPipeline.prime([copy])
            localChecker.linkVisibilityError = nil
            do {
                let result = try await localPipeline.resolve(copy)
                XCTFail("priming must preserve cancellation for resolve: \(result.decision)")
            } catch {
                XCTAssertTrue(UploadError.isCancellation(error))
                XCTAssertFalse(Task.isCancelled)
            }
            XCTAssertFalse(localStore.record(for: copy.source)?.provesUpload == true)
            await localPipeline.invalidateCachedRemoteState()
            let retried = try await localPipeline.resolve(copy)
            XCTAssertEqual(retried.decision, .skip(.knownFromManifest, remoteLinkID: "active"))
        }
    }

    func testDraftContentCancellationPropagatesButOrdinaryFailureKeepsDraftBlocked() async throws {
        for failure in transportCancellations + [UploadError.backend("unavailable")] {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let digest = Data(repeating: 7, count: 20)
            let d = descriptor(digest: digest)
            localChecker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
                .init(
                    nameHash: "nh(IMG_1.HEIC)", contentHash: "other-content", linkState: .draft,
                    linkID: "foreign-draft", clientUID: "other-client")
            ]
            localChecker.contentFindError = failure
            do {
                let result = try await localPipeline.resolve(d)
                XCTAssertFalse(UploadError.isCancellation(failure), "draft fallback must propagate cancellation")
                XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: "foreign-draft"))
            } catch {
                XCTAssertTrue(UploadError.isCancellation(failure), "ordinary failure must keep the draft blocked")
                XCTAssertTrue(UploadError.isCancellation(error))
                XCTAssertFalse(Task.isCancelled)
            }
            XCTAssertFalse(try XCTUnwrap(localStore.record(for: d.source)).provesUpload)
            XCTAssertEqual(localChecker.exactFindCallCount, 0)
        }
    }

    /// A foreign draft blocks the name. An earlier check saw the copy with these bytes in the trash, and the person
    /// restored it since. The next check reads its state again instead of the cached answer and adopts the copy (#877).
    func testADraftBlockedCheckReadsACachedInactiveCopyAgain() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            .init(
                nameHash: "nh(IMG_1.HEIC)", contentHash: "other-content", linkState: .draft,
                linkID: "foreign-draft", clientUID: "other-client")
        ]
        checker.remoteItemsByContentHash[contentHash] = RemotePhotoDuplicate(
            nameHash: "nh(old-name.HEIC)", contentHash: contentHash, linkState: .active, linkID: "restored")
        checker.linkVisibilityByID["restored"] = RemoteLinkVisibility(isActive: false, mainPhotoLinkID: nil)
        let blocked = try await pipeline.resolve(d)
        XCTAssertEqual(blocked.decision, .skip(.draftExists, remoteLinkID: "foreign-draft"))

        checker.linkVisibilityByID["restored"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let reads = checker.linkVisibilityCallCount
        let settled = try await pipeline.resolve(d)

        XCTAssertEqual(settled.decision, .skip(.activeDuplicate, remoteLinkID: "restored"))
        XCTAssertEqual(checker.linkVisibilityCallCount, reads + 1, "one read of the copy in this check")
    }

    /// A passing network failure while a draft blocks the name ends the check like in any other check: the error goes
    /// to the runner, which retries without an attempt. Another failure still leaves the draft protected (#877).
    func testATransientNetworkFailureOfADraftBlockedCheckIsNotTakenForTheDraft() async throws {
        let failures: [any Error] = [
            UploadError.transport(code: NSURLErrorTimedOut, message: "timed out"), URLError(.networkConnectionLost),
        ]
        for failure in failures {
            let localStore = FakeIdentityStore()
            let localChecker = FakeChecker()
            let localPipeline = UploadDedupePipeline(store: localStore, checker: localChecker)
            let d = descriptor(digest: Data(repeating: 7, count: 20))
            localChecker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
                .init(
                    nameHash: "nh(IMG_1.HEIC)", contentHash: "other-content", linkState: .draft,
                    linkID: "foreign-draft", clientUID: "other-client")
            ]
            localChecker.contentFindError = failure
            do {
                let result = try await localPipeline.resolve(d)
                XCTFail("a passing network failure must not become the draft decision: \(result.decision)")
            } catch {
                XCTAssertTrue(BackupSyncRunner.isTransientNetwork(error), "\(error)")
            }
            XCTAssertNotEqual(localStore.record(for: d.source)?.provesUpload, true)
        }
    }

    func testARetryableServiceFailureOfADraftBlockedCheckIsNotTakenForTheDraft() async throws {
        let d = descriptor(digest: Data(repeating: 7, count: 20))
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            .init(
                nameHash: "nh(IMG_1.HEIC)", contentHash: "other-content", linkState: .draft,
                linkID: "foreign-draft", clientUID: "other-client")
        ]
        for code in [429, 503] {
            checker.contentFindError = UploadError.retryableBackend(code: code, message: "service unavailable")
            do {
                let result = try await pipeline.resolve(d)
                XCTFail("a retryable service failure must not become the draft decision: \(result.decision)")
            } catch {
                guard case UploadError.retryableBackend(let actualCode, let message) = error else {
                    XCTFail("expected the original retryable service failure, got \(error)")
                    continue
                }
                XCTAssertEqual(actualCode, code)
                XCTAssertEqual(message, "service unavailable")
            }
            XCTAssertNotEqual(store.record(for: d.source)?.provesUpload, true)
        }
    }

    func testExplicitTrashDefersCachedAdoptionToTheNormalSameNameDecision() async throws {
        let digest = Data(repeating: 7, count: 20)
        let active = descriptor(path: "/other/active.HEIC", digest: digest)
        let first = try await pipeline.resolve(active)
        try await pipeline.recordUploaded(
            active, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "cached-other-name")
        let copy = descriptor(digest: digest)
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            .init(
                nameHash: "nh(IMG_1.HEIC)", contentHash: first.identity.contentHash, linkState: .trashed,
                linkID: "trash"),
            .init(
                nameHash: "nh(IMG_1.HEIC)", contentHash: first.identity.contentHash, linkState: .active,
                linkID: "same-name-active"),
        ]
        let result = try await pipeline.resolve(copy)
        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "same-name-active"))
        XCTAssertEqual(store.record(for: copy.source)?.remoteLinkID, "same-name-active")
    }

    func testRemoteContentDuplicateWithDifferentNameSkipsWithoutUpload() async throws {
        hasher.contentSeeds["/local/renamed-copy.HEIC"] = "already-remote-bytes"
        let sha1 = fakeSHA1Hex(seed: "already-remote-bytes")
        let contentHash = "ch(\(sha1))"
        checker.remoteItemsByContentHash[contentHash] = RemotePhotoDuplicate(
            nameHash: "nh(IMG_0001.HEIC)",
            contentHash: contentHash,
            linkState: .active,
            linkID: "remote-existing"
        )

        let local = descriptor(path: "/local/renamed-copy.HEIC")
        let result = try await pipeline.resolve(local)

        XCTAssertEqual(checker.contentFindCallCount, 1, "renamed content still needs the account-wide fallback")

        XCTAssertEqual(
            result.decision, .skip(.activeDuplicate, remoteLinkID: "remote-existing"),
            "remote content identity must win even when the name hash is different")
        XCTAssertEqual(
            checker.findBatches.count, 1,
            "the cheap Proton name-hash check must precede the renamed-content fallback")
        let row = store.record(for: local.source)
        XCTAssertEqual(row?.outcome, UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)
        XCTAssertEqual(row?.remoteLinkID, "remote-existing")
    }

    func testExactNameAndContentDuplicateAvoidsAccountWideContentIndex() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)",
                contentHash: contentHash,
                linkState: .active,
                linkID: "remote-existing"
            )
        ]
        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "remote-existing"))
        XCTAssertEqual(
            checker.exactFindCallCount, 0,
            "the batched normal path must not add one SDK request per duplicate")
        XCTAssertEqual(
            checker.contentFindCallCount, 0,
            "the batched Proton name/content proof must not build the full remote content index")
    }

    func testSameNameDifferentContentStillUsesAccountWideFallback() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)",
                contentHash: "different-content",
                linkState: .active,
                linkID: "name-collision"
            )
        ]
        checker.remoteItemsByContentHash[contentHash] = RemotePhotoDuplicate(
            nameHash: "nh(old-name.HEIC)",
            contentHash: contentHash,
            linkState: .active,
            linkID: "actual-twin"
        )

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "actual-twin"))
        XCTAssertEqual(checker.contentFindCallCount, 1)
        XCTAssertEqual(checker.exactFindCallCount, 0)
    }

    func testDraftOnlyCandidateDoesNotInvokeSDKExactActiveLookup() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)",
                contentHash: contentHash,
                linkState: .draft,
                linkID: "draft",
                clientUID: "other-client"
            )
        ]

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: "draft"))
        XCTAssertEqual(checker.exactFindCallCount, 0)
    }

    func testOwnDraftSurvivesContentFallbackAsReplacementDecision() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        let draft = RemotePhotoDuplicate(
            nameHash: "nh(IMG_1.HEIC)",
            contentHash: contentHash,
            linkState: .draft,
            linkID: "stale-draft",
            clientUID: "this-installation"
        )
        checker.remoteItemsByNameHash[draft.nameHash] = [draft]
        checker.remoteItemsByContentHash[contentHash] = draft
        pipeline = UploadDedupePipeline(
            store: store,
            hasher: hasher,
            checker: checker,
            currentClientUID: "this-installation"
        )

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
        await pipeline.uploadDidFail(d)
    }

    func testPrecomputedDigestAvoidsReadingTheExportAgain() async throws {
        let digest = Data(repeating: 0xA5, count: 20)
        let missingURL = URL(fileURLWithPath: "/does-not-exist/photo.heic")
        let descriptor = UploadResourceDescriptor(
            source: .file(missingURL),
            fileURL: missingURL,
            filename: "photo.heic",
            fileSize: 123,
            modificationDate: Date(timeIntervalSince1970: 1),
            precomputedSHA1Digest: digest
        )

        let actual = try await UploadFileHasher().sha1(of: descriptor)
        XCTAssertEqual(actual, digest)
    }

    func testRemoteStateInvalidationPropagatesToContentIndexOwner() async {
        XCTAssertEqual(checker.invalidateCallCount, 0)

        await pipeline.invalidateCachedRemoteState()

        XCTAssertEqual(
            checker.invalidateCallCount, 1,
            "stale-name invalidation must also drop backend content-index state")
    }

    func testDedupeUnavailableResolverFailsBeforeUploadDecision() async {
        let resolver = DedupeUnavailableIdentityResolver()
        do {
            _ = try await resolver.resolve(descriptor())
            XCTFail("expected fail-closed resolver to throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Duplicate protection is unavailable"))
        }
    }

    func testTrashedContentRowIsNeverTrustedAsBackedUp() async throws {
        hasher.contentSeeds["/sync1/IMG_1.HEIC"] = "trashed-bytes"
        hasher.contentSeeds["/sync2/IMG_1.HEIC"] = "trashed-bytes"
        let contentHash = "ch(\(fakeSHA1Hex(seed: "trashed-bytes")))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)", contentHash: contentHash, linkState: .trashed, linkID: "t-1"
            )
        ]

        let original = try await pipeline.resolve(descriptor(path: "/sync1/IMG_1.HEIC"))
        XCTAssertEqual(original.decision, .skip(.trashedDuplicate, remoteLinkID: "t-1"))

        // The copy shares the bytes, but the persisted trashed outcome must not satisfy the
        // content lookup - the deletion stays respected and re-checked, never "backed up".
        let copy = try await pipeline.resolve(descriptor(path: "/sync2/IMG_1.HEIC"))
        XCTAssertEqual(copy.decision, .skip(.trashedDuplicate, remoteLinkID: "t-1"))
    }

    func testConcurrentIdenticalContentWaitsForUploadThenSkips() async throws {
        hasher.contentSeeds["/sync1/IMG_1.HEIC"] = "dup-bytes"
        hasher.contentSeeds["/sync2/copy.HEIC"] = "dup-bytes"

        let first = descriptor(path: "/sync1/IMG_1.HEIC")
        let resolvedFirst = try await pipeline.resolve(first)
        XCTAssertEqual(resolvedFirst.decision, .upload, "first claims the content upload")

        let second = descriptor(path: "/sync2/copy.HEIC")
        let pipeline = self.pipeline!
        let secondTask = Task { try await pipeline.resolve(second) }
        try await Task.sleep(for: .milliseconds(50))  // let it reach the coalescing wait

        try await pipeline.recordUploaded(
            first, identity: resolvedFirst.identity,
            remoteVolumeID: "vol", remoteLinkID: "link-a")
        let resolvedSecond = try await secondTask.value

        XCTAssertEqual(
            resolvedSecond.decision, .skip(.knownFromManifest, remoteLinkID: "link-a"),
            "identical bytes resolved concurrently must wait and then skip, not double-upload")
    }

    func testUploadedManifestWriteFailureReleasesWaiterAndForcesRemoteRecheck() async throws {
        hasher.contentSeeds["/sync1/IMG_1.HEIC"] = "dup-bytes"
        hasher.contentSeeds["/sync2/copy.HEIC"] = "dup-bytes"

        let first = descriptor(path: "/sync1/IMG_1.HEIC")
        let resolvedFirst = try await pipeline.resolve(first)
        let second = descriptor(path: "/sync2/copy.HEIC")
        let pipeline = self.pipeline!
        let secondTask = Task { try await pipeline.resolve(second) }
        try await Task.sleep(for: .milliseconds(50))

        checker.remoteItemsByContentHash[resolvedFirst.identity.contentHash] = RemotePhotoDuplicate(
            nameHash: resolvedFirst.identity.nameHash,
            contentHash: resolvedFirst.identity.contentHash,
            linkState: .active,
            linkID: "server-link"
        )
        store.rejectNextUpsert()

        do {
            try await pipeline.recordUploaded(
                first,
                identity: resolvedFirst.identity,
                remoteVolumeID: "vol",
                remoteLinkID: "server-link"
            )
            XCTFail("an unpersisted upload outcome must not be reported as settled")
        } catch {
            // The waiter must be released to consult fresh server state.
        }

        let resolvedSecond = try await secondTask.value
        XCTAssertEqual(resolvedSecond.decision, .skip(.activeDuplicate, remoteLinkID: "server-link"))
        XCTAssertEqual(checker.invalidateCallCount, 1)
    }

    func testUploadFailureReleasesWaiterToUploadItself() async throws {
        hasher.contentSeeds["/sync1/IMG_1.HEIC"] = "dup-bytes"
        hasher.contentSeeds["/sync2/copy.HEIC"] = "dup-bytes"

        let first = descriptor(path: "/sync1/IMG_1.HEIC")
        let resolvedFirst = try await pipeline.resolve(first)
        XCTAssertEqual(resolvedFirst.decision, .upload)

        let second = descriptor(path: "/sync2/copy.HEIC")
        let pipeline = self.pipeline!
        let secondTask = Task { try await pipeline.resolve(second) }
        try await Task.sleep(for: .milliseconds(50))

        await pipeline.uploadDidFail(first)
        let resolvedSecond = try await secondTask.value

        XCTAssertEqual(
            resolvedSecond.decision, .upload,
            "after the owner's upload fails, a waiting identical item takes over")
        await pipeline.uploadDidFail(second)  // settle the taken-over claim
    }

    func testFreshFileWithNoRemoteMatchUploads() async throws {
        let result = try await pipeline.resolve(descriptor())

        XCTAssertEqual(result.decision, .upload)
        XCTAssertEqual(result.identity.correctedName, "IMG_1.HEIC")
        XCTAssertEqual(result.identity.nameHash, "nh(IMG_1.HEIC)")
        XCTAssertEqual(result.identity.contentHash, "ch(\(result.identity.sha1Hex))")
        XCTAssertEqual(result.identity.sha1Digest.count, 20)
        XCTAssertEqual(hasher.hashCount, 1)
        // Identity persisted (crash-safe) without an outcome.
        let row = store.record(for: .file(URL(fileURLWithPath: "/photos/IMG_1.HEIC")))
        XCTAssertEqual(row?.sha1Hex, result.identity.sha1Hex)
        XCTAssertNil(row?.outcome)
    }

    func testSecondResolveReusesCachedHashes() async throws {
        let d = descriptor()
        _ = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        let nameHashCallsAfterFirst = checker.nameHashCalls
        _ = try await pipeline.resolve(d)

        XCTAssertEqual(hasher.hashCount, 1, "unchanged file must not rehash")
        XCTAssertEqual(checker.nameHashCalls, nameHashCallsAfterFirst, "valid manifest row must reuse HMACs")
    }

    func testChangedSizeInvalidatesCachedHashes() async throws {
        let first = descriptor(size: 1000)
        _ = try await pipeline.resolve(first)
        await pipeline.uploadDidFail(first)
        _ = try await pipeline.resolve(descriptor(size: 1001))
        XCTAssertEqual(hasher.hashCount, 2)
    }

    func testChangedModificationDateInvalidatesCachedHashes() async throws {
        let first = descriptor(mtime: 1_700_000_000)
        _ = try await pipeline.resolve(first)
        await pipeline.uploadDidFail(first)
        _ = try await pipeline.resolve(descriptor(mtime: 1_700_000_001))
        XCTAssertEqual(hasher.hashCount, 2)
    }

    func testHashKeyEpochChangeRecomputesHMACsButNotSHA1() async throws {
        let d = descriptor()
        _ = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        let callsAfterFirst = checker.nameHashCalls
        checker.epoch = "epoch-2"
        _ = try await pipeline.resolve(d)

        XCTAssertEqual(hasher.hashCount, 1, "SHA-1 does not depend on the hash key")
        XCTAssertGreaterThan(checker.nameHashCalls, callsAfterFirst, "HMACs must be recomputed for a new key epoch")
    }

    func testActiveDuplicateSkipsAndPersistsOutcome() async throws {
        let d = descriptor()
        // Resolve once to learn the content hash the fake produces, then plant the remote twin.
        let probe = try await pipeline.resolve(d)
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)", contentHash: probe.identity.contentHash, linkState: .active,
                linkID: "link-9")
        ]
        // New pipeline so the (empty) per-run duplicate cache from the probe doesn't linger.
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        let result = try await pipeline.resolve(d)
        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "link-9"))

        let row = store.record(for: d.source)
        XCTAssertEqual(row?.outcome, UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)
        XCTAssertEqual(row?.remoteLinkID, "link-9")
    }

    func testManifestKnownDuplicateSkipsWithoutAnyRemoteCall() async throws {
        let d = descriptor()
        let probe = try await pipeline.resolve(d)
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)", contentHash: probe.identity.contentHash, linkState: .active,
                linkID: "link-9")
        ]
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        _ = try await pipeline.resolve(d)  // records duplicateActive
        let callsAfterConfirmation = checker.findCallCount
        let hashesAfterConfirmation = hasher.hashCount

        // Third resolve, fresh pipeline (fresh run): manifest fast path, no query, no hashing.
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.knownFromManifest, remoteLinkID: "link-9"))
        XCTAssertEqual(checker.findCallCount, callsAfterConfirmation, "manifest hit must not re-query")
        XCTAssertEqual(hasher.hashCount, hashesAfterConfirmation, "manifest hit must not rehash")
    }

    /// A photo library source keeps its name, size, and capture-date mtime when the user edits it again. Only the
    /// digest read from the new bytes proves the change, so the manifest must not answer for the old bytes.
    func testChangedPrecomputedDigestIsNotAnsweredFromTheManifest() async throws {
        let before = Data(repeating: 0x11, count: 20)
        let after = Data(repeating: 0x22, count: 20)
        let original = descriptor(digest: before)
        let first = try await pipeline.resolve(original)
        XCTAssertEqual(first.decision, .upload)
        try await pipeline.recordUploaded(
            original, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "old-link")

        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let unchanged = try await pipeline.resolve(original)
        XCTAssertEqual(unchanged.decision, .skip(.knownFromManifest, remoteLinkID: "old-link"))

        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let edited = try await pipeline.resolve(descriptor(digest: after))
        XCTAssertEqual(edited.decision, .upload, "new bytes with the same name and size must upload")
        XCTAssertEqual(edited.identity.sha1Hex, UploadContentSHA1.hexString(digest: after))
        XCTAssertEqual(hasher.hashCount, 0, "a supplied digest needs no hashing")
    }

    func testRecordUploadedEnablesManifestFastPathNextRun() async throws {
        let d = descriptor()
        let result = try await pipeline.resolve(d)
        XCTAssertEqual(result.decision, .upload)
        try await pipeline.recordUploaded(d, identity: result.identity, remoteVolumeID: "vol", remoteLinkID: "new-link")

        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let second = try await pipeline.resolve(d)
        XCTAssertEqual(second.decision, .skip(.knownFromManifest, remoteLinkID: "new-link"))
    }

    func testACachedSecondaryDoesNotCountWithoutItsMain() async throws {
        let file = URL(fileURLWithPath: "/photos/IMG_1.MOV")
        let secondary = UploadResourceDescriptor(
            source: .file(file, resource: .livePairedVideo), fileURL: file, filename: file.lastPathComponent,
            fileSize: 1_000, modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            mainRemoteLinkID: "main", backupRevision: .init(rawValue: 1))
        let prepared = try await pipeline.resolve(secondary)
        XCTAssertEqual(prepared.decision, .upload)
        try await pipeline.recordUploaded(
            secondary, identity: prepared.identity, remoteVolumeID: "vol", remoteLinkID: "video")
        checker.linkVisibilityByID["video"] = .init(
            isActive: true, mainPhotoLinkID: "main", hasExplicitState: true)
        checker.linkVisibilityByID["main"] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let active = try await pipeline.resolve(secondary)
        XCTAssertEqual(active.decision, .skip(.knownFromManifest, remoteLinkID: "video"))

        checker.linkVisibilityByID.removeValue(forKey: "main")
        do {
            _ = try await pipeline.resolve(secondary)
            XCTFail("The listed video cannot prove a backup whose main is missing")
        } catch let error as UploadError {
            guard case .internalFailure(.remoteCopyNotFinal) = error else { throw error }
        }
    }

    func testALegacyStandaloneDuplicateLeavesItsMissingRelationRunnable() async throws {
        let file = URL(fileURLWithPath: "/photos/IMG_1.HEIC")
        let source = UploadSourceIdentity(
            kind: .photoLibraryAsset, identifier: "edited", resource: .photoKit(role: "originalPhoto", ordinal: 0))
        let original = UploadResourceDescriptor(
            source: source,
            fileURL: file, filename: file.lastPathComponent, fileSize: 1_000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            mainRemoteLinkID: "edited-main", backupRevision: .init(rawValue: 1))
        let first = try await pipeline.resolve(original)
        XCTAssertEqual(first.decision, .upload)
        try await pipeline.recordUploaded(
            original, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "legacy-main")
        var legacy = try XCTUnwrap(store.record(for: original.source))
        legacy.remoteLinkID = "legacy-main"
        legacy.outcome = UploadIdentityManifestStore.Outcome.duplicateActive.rawValue
        XCTAssertTrue(store.upsert(legacy))
        let activeMain = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        checker.linkVisibilityByID = ["legacy-main": activeMain, "edited-main": activeMain]
        let oldCopy = RemotePhotoDuplicate(
            nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
            linkState: .active, linkID: "legacy-main")
        checker.remoteItemsByNameHash[first.identity.nameHash] = [oldCopy]
        checker.remoteItemsByContentHash[first.identity.contentHash] = oldCopy

        var withoutRole = activeMain
        withoutRole.hasExplicitPhotoState = false
        var withoutState = activeMain
        withoutState.hasExplicitState = false
        var contradictory = activeMain
        contradictory.trashTime = 1
        let trashed = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1)
        for (main, copy) in [
            (nil, activeMain), (activeMain, withoutRole), (activeMain, withoutState), (activeMain, trashed),
            (activeMain, contradictory),
        ] as [(RemoteLinkVisibility?, RemoteLinkVisibility)] {
            checker.linkVisibilityByID = ["legacy-main": copy]
            checker.linkVisibilityByID["edited-main"] = main
            let lookups = checker.findCallCount
            do {
                _ = try await pipeline.resolve(original)
                await pipeline.uploadDidFail(original)
                XCTFail("An unproved main or legacy role must keep this resource runnable")
            } catch let error as UploadError {
                guard case .internalFailure(.remoteCopyNotFinal) = error else { throw error }
            }
            XCTAssertEqual(checker.findCallCount, lookups, "Only explicit live evidence can start a legacy recheck")
        }
        checker.linkVisibilityByID = ["legacy-main": activeMain, "edited-main": activeMain]

        var uploaded = legacy
        uploaded.outcome = UploadIdentityManifestStore.Outcome.uploaded.rawValue
        XCTAssertTrue(store.upsert(uploaded))
        do {
            _ = try await pipeline.resolve(original)
            await pipeline.uploadDidFail(original)
            XCTFail("A misbound upload must keep this resource runnable")
        } catch let error as UploadError {
            guard case .internalFailure(.remoteCopyNotFinal) = error else { throw error }
        }
        XCTAssertTrue(store.upsert(legacy))

        checker.onNameLookup = { [checker] _ in checker?.linkVisibilityByID.removeValue(forKey: "edited-main") }
        do {
            _ = try await pipeline.resolve(original)
            await pipeline.uploadDidFail(original)
            XCTFail("The duplicate query lost the main that the related upload requires")
        } catch let error as UploadError {
            guard case .internalFailure(.remoteCopyNotFinal) = error else { throw error }
        }
        checker.onNameLookup = nil
        checker.linkVisibilityByID["edited-main"] = activeMain

        let result = try await pipeline.resolve(original)
        XCTAssertEqual(result.decision, .upload, "the active original cannot settle the missing relation")
        XCTAssertEqual(result.identity, first.identity)
        XCTAssertEqual(hasher.hashCount, 1, "the next check reuses the saved bytes' identity")
    }

    func testKnownUploadedResourceRevalidationUsesSDKExactActiveProof() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        try await pipeline.recordUploaded(
            d,
            identity: first.identity,
            remoteVolumeID: "vol",
            remoteLinkID: "uploaded-link"
        )
        checker.exactActiveDuplicates = [PhotoUID(volumeID: "vol", nodeID: "uploaded-link")]
        let detailedCallsBefore = checker.findCallCount
        let contentCallsBefore = checker.contentFindCallCount

        let decision = try await pipeline.revalidateKnownRemote(d)

        XCTAssertEqual(decision, .skip(.activeDuplicate, remoteLinkID: "uploaded-link"))
        XCTAssertEqual(checker.exactFindCallCount, 1)
        XCTAssertEqual(
            checker.findCallCount, detailedCallsBefore,
            "an exact SDK proof must handle the one-item revalidation")
        XCTAssertEqual(checker.contentFindCallCount, contentCallsBefore)
    }

    /// A recheck forgets the manifest link of an uploaded photo that Proton no longer shows. Without it the manifest
    /// would settle the photo again without a server question. After it the check asks the server: a photo in the
    /// Proton trash is skipped as deleted, a missing one uploads, and a photo still in Proton is found again.
    func testAForgottenManifestLinkMakesTheNextCheckAskTheServer() async throws {
        let cases: [(name: String, state: RemotePhotoDuplicate.LinkState?)] = [
            ("TRASHED", .trashed), ("GONE", nil), ("ACTIVE", .active),
        ]
        var identities: [String: UploadIdentity] = [:]
        for (name, _) in cases {
            let d = descriptor(path: "/photos/IMG_\(name).HEIC")
            let first = try await pipeline.resolve(d)
            identities[name] = first.identity
            try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: name)
        }
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let known = try await pipeline.resolve(descriptor(path: "/photos/IMG_GONE.HEIC"))
        XCTAssertEqual(known.decision, .skip(.knownFromManifest, remoteLinkID: "GONE"), "the shortcut before a recheck")

        for (name, state) in cases {
            let d = descriptor(path: "/photos/IMG_\(name).HEIC")
            XCTAssertTrue(store.forgetRemoteLinks([name], of: d.source))
            // The server's state of each case: the upload is gone from the content index of active photos.
            let identity = try XCTUnwrap(identities[name])
            checker.remoteItemsByContentHash[identity.contentHash] = nil
            if let state {
                checker.remoteItemsByNameHash["nh(IMG_\(name).HEIC)"] = [
                    RemotePhotoDuplicate(
                        nameHash: "nh(IMG_\(name).HEIC)", contentHash: identity.contentHash, linkState: state,
                        linkID: "\(name)-remote")
                ]
            }
        }
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let trashed = try await pipeline.resolve(descriptor(path: "/photos/IMG_TRASHED.HEIC"))
        let gone = try await pipeline.resolve(descriptor(path: "/photos/IMG_GONE.HEIC"))
        let active = try await pipeline.resolve(descriptor(path: "/photos/IMG_ACTIVE.HEIC"))

        XCTAssertEqual(trashed.decision, .skip(.trashedDuplicate, remoteLinkID: "TRASHED-remote"))
        XCTAssertEqual(gone.decision, .upload)
        XCTAssertEqual(active.decision, .skip(.activeDuplicate, remoteLinkID: "ACTIVE-remote"))
    }

    func testPurgedMainBindingAllowsTheDeletionChoiceAndFindsAReplacement() async throws {
        let file = descriptor()
        let primary = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "purged-main")
        let d = UploadResourceDescriptor(
            source: primary, fileURL: file.fileURL, filename: file.filename, fileSize: file.fileSize,
            modificationDate: file.modificationDate
        ).withBackupRevision(.init(date: file.modificationDate))
        let first = try await pipeline.resolve(d)
        try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "gone-main")
        checker.linkVisibilityByID["gone-main"] = .some(nil)
        checker.deletionMetadata = .init(states: [:], complete: true)

        let stale = RemotePhotoDuplicate(
            nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
            linkState: .active, linkID: "gone-main")
        checker.remoteItemsByNameHash[first.identity.nameHash] = [stale]
        let missing = try await pipeline.resolve(d)
        XCTAssertEqual(missing.decision, .skip(.deletedRemotely, remoteLinkID: "gone-main"))

        let live = RemotePhotoDuplicate(
            nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
            linkState: .active, linkID: "current-main")
        checker.remoteItemsByNameHash[first.identity.nameHash] = [stale, live]
        checker.deletionMetadata = .init(states: [:], complete: false)
        await assertWaitsForTheRemoteCopy(d)
        checker.deletionMetadata = .init(states: ["gone-main": 2], complete: true)
        await assertWaitsForTheRemoteCopy(d)
        checker.deletionMetadata = .init(states: [:], complete: true)
        let found = try await pipeline.resolve(d)
        XCTAssertEqual(found.decision, .skip(.activeDuplicate, remoteLinkID: "current-main"))
    }

    func testPurgedRelatedBindingsAllowTheDeletionChoiceWithoutPriorTrash() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: dir))
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, replacementJournal: journal)
        checker.linkVisibilityByID["retained-main"] = .init(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        checker.deletionMetadata = .init(states: [:], complete: true)
        let resources: [UploadSourceIdentity.Resource] = [.livePairedVideo, .photoKit(role: "photo", ordinal: 1)]
        for resource in resources {
            let file = descriptor(path: "/photos/\(resource.rawValue).HEIC")
            let revision = UploadBackupRevision(date: file.modificationDate)
            let source = UploadSourceIdentity(
                kind: .photoLibraryAsset, identifier: resource.rawValue, resource: resource)
            let d = UploadResourceDescriptor(
                source: source, fileURL: file.fileURL, filename: file.filename, fileSize: file.fileSize,
                modificationDate: file.modificationDate
            ).withBackupRevision(revision).relatedTo(mainRemoteLinkID: "retained-main")
            let first = try await pipeline.resolve(d)
            let link = "gone-\(resource.rawValue)"
            try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: link)
            checker.linkVisibilityByID[link] = .some(nil)

            let missing = try await pipeline.resolve(d)
            XCTAssertEqual(missing.decision, .skip(.deletedRemotely, remoteLinkID: link))
            let primary = UploadSourceIdentity(kind: source.kind, identifier: source.identifier)
            try journal.backUpAgain(revision: revision, for: primary)
            let proofSnapshot = AsyncTestSignal()
            checker.onBackupSnapshotLookup = { links in if links == [link] { proofSnapshot.fire() } }
            checker.deletionMetadata = .init(states: [:], complete: false)
            await assertWaitsForTheRemoteCopy(d)
            checker.deletionMetadata = .init(states: [link: 2], complete: true)
            await assertWaitsForTheRemoteCopy(d)
            checker.deletionMetadata = .init(states: [:], complete: true)

            let allowed = try await pipeline.resolve(d)

            XCTAssertEqual(allowed.decision, .upload)
            XCTAssertTrue(proofSnapshot.hasFired)
            await pipeline.uploadDidFail(d)
        }
    }

    func testDraftWithTrashTimestampDoesNotSettleAnUploadedBindingAsDeleted() async throws {
        let file = descriptor()
        let d = file.withBackupRevision(.init(date: file.modificationDate))
        let first = try await pipeline.resolve(d)
        try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "draft")
        checker.linkVisibilityByID["draft"] = .init(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1, isExplicitDraft: true)

        await assertWaitsForTheRemoteCopy(d)
        XCTAssertEqual(store.record(for: d.source)?.outcome, UploadIdentityManifestStore.Outcome.uploaded.rawValue)
    }

    func testAutomaticTrustedMatchUsesTheBackupPriorityBeforeCheckingTheName() async throws {
        let digest = Data(repeating: 7, count: 20)
        let original = descriptor(path: "/other/original.heic", digest: digest)
        let initial = try await pipeline.resolve(original)
        try await pipeline.recordUploaded(
            original, identity: initial.identity, remoteVolumeID: "vol", remoteLinkID: "a")
        checker.linkVisibilityByID["a"] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let proof = AsyncTestSignal()
        let proofBeforeName = AsyncTestSignal()
        checker.onBackupProofLookup = { links in if links == ["a"] { proof.fire() } }
        checker.onNameLookup = { _ in if proof.hasFired { proofBeforeName.fire() } }

        let result = try await pipeline.resolve(descriptor(digest: digest).withBackupRevision(.init(rawValue: 1)))

        XCTAssertEqual(result.decision, .skip(.knownFromManifest, remoteLinkID: "a"))
        XCTAssertTrue(proofBeforeName.hasFired)
    }

    func testAutomaticReplacingEditReadsTheReplacementCandidatesAtBackupPriority() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: dir))
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, replacementJournal: journal)
        let file = descriptor()
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "edited")
        func edit(_ byte: UInt8, _ revision: Int64) -> UploadResourceDescriptor {
            .init(
                source: source, fileURL: file.fileURL, filename: file.filename, fileSize: file.fileSize,
                modificationDate: file.modificationDate.addingTimeInterval(Double(revision)),
                precomputedSHA1Digest: Data(repeating: byte, count: 20), isEditedPhoto: revision != 1,
                backupRevision: .init(rawValue: revision))
        }
        let after = edit(2, 2)
        let content = "ch(\(UploadContentSHA1.hexString(digest: Data(repeating: 2, count: 20))))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [activeRow("new", contentHash: content)]
        let before = edit(1, 1)
        let initial = try await pipeline.resolve(before)
        try await pipeline.recordUploaded(
            before, identity: initial.identity, remoteVolumeID: "vol", remoteLinkID: "old")
        for link in ["new", "old"] {
            checker.linkVisibilityByID[link] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        }
        let proof = AsyncTestSignal()
        checker.onBackupProofLookup = { links in if links == ["new", "old"] { proof.fire() } }

        let result = try await pipeline.resolve(after)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "new"))
        XCTAssertTrue(proof.hasFired)
    }

    func testAnUnprimedBackupReadsTheRootRoleThroughTheBackupProofRoute() async throws {
        let file = descriptor()
        let d = file.withBackupRevision(.init(date: file.modificationDate))
        let content = "ch(\(fakeSHA1Hex(seed: file.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            .init(nameHash: "nh(IMG_1.HEIC)", contentHash: content, linkState: .active, linkID: "main")
        ]
        let proofRead = AsyncTestSignal()
        checker.onBackupProofLookup = { links in if links == ["main"] { proofRead.fire() } }

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "main"))
        XCTAssertTrue(proofRead.hasFired)
    }

    func testCancellingAManifestProofDoesNotWaitForTransport() async throws {
        let file = descriptor()
        let d = file.withBackupRevision(.init(date: file.modificationDate))
        let first = try await pipeline.resolve(d)
        try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "active")
        checker.linkVisibilityByID["active"] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let started = AsyncTestSignal()
        let release = AsyncTestSignal()
        let finished = AsyncTestSignal()
        checker.visibilityLookupGate = {
            started.fire()
            await release.wait()
        }
        let pipeline = try XCTUnwrap(self.pipeline)
        let resolver = Task {
            defer { finished.fire() }
            return try await pipeline.resolve(d)
        }
        await started.wait()
        resolver.cancel()
        let watchdog =
            ProcessInfo.processInfo.environment["EM_TEST_SAFETY_NET_SECONDS"].flatMap(Int.init)
            .map { Duration.seconds($0) } ?? AsyncTestSignal.hangLimit
        let cancelledWhileHeld = await finished.wait(limit: watchdog)
        release.fire()

        XCTAssertTrue(cancelledWhileHeld)
        do {
            _ = try await resolver.value
            XCTFail("Cancelled backup proof must throw")
        } catch is CancellationError {}
    }

    func testReplacingEditCannotUploadOverAnotherTrashedVideoWithAnUnknownRole() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: dir))
        let primary = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "edited")
        let video = UploadSourceIdentity(kind: primary.kind, identifier: primary.identifier, resource: .livePairedVideo)
        let file = descriptor(path: "/photos/IMG_1.MOV")
        let revision = UploadBackupRevision(date: file.modificationDate)
        let d = UploadResourceDescriptor(
            source: video, fileURL: file.fileURL, filename: file.filename, fileSize: file.fileSize,
            modificationDate: file.modificationDate, mainRemoteLinkID: "new-main", requiresRelatedMatch: true,
            backupRevision: revision)
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "purged")
        var retained = try XCTUnwrap(store.record(for: video))
        retained.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
        XCTAssertTrue(store.upsert(retained))
        try journal.backUpAgain(revision: revision, for: primary)
        checker.deletionMetadata = .init(states: [:], complete: true)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: .trashed, linkID: "unknown-role")
        ]
        checker.linkVisibilityByID["unknown-role"] = .init(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1, hasExplicitPhotoState: false)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, replacementJournal: journal)

        await assertWaitsForTheRemoteCopy(d)
        XCTAssertEqual(store.record(for: video)?.remoteLinkID, "purged")
    }

    func testReplacingEditCannotUploadOverATrashedVideoWithoutALink() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: dir))
        let primary = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "edited")
        let video = UploadSourceIdentity(kind: primary.kind, identifier: primary.identifier, resource: .livePairedVideo)
        let file = descriptor(path: "/photos/IMG_1.MOV")
        let revision = UploadBackupRevision(date: file.modificationDate)
        let d = UploadResourceDescriptor(
            source: video, fileURL: file.fileURL, filename: file.filename, fileSize: file.fileSize,
            modificationDate: file.modificationDate, mainRemoteLinkID: "new-main", requiresRelatedMatch: true,
            backupRevision: revision)
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "purged")
        var retained = try XCTUnwrap(store.record(for: video))
        retained.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
        XCTAssertTrue(store.upsert(retained))
        try journal.backUpAgain(revision: revision, for: primary)
        checker.deletionMetadata = .init(states: [:], complete: true)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: .trashed, linkID: nil)
        ]
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, replacementJournal: journal)

        await assertWaitsForTheRemoteCopy(d)
        XCTAssertEqual(store.record(for: video)?.remoteLinkID, "purged")
    }

    func testSecondaryDraftOrUnknownStateWithATrashDateDoesNotProveDeletion() async throws {
        let file = descriptor(path: "/photos/IMG_1.MOV")
        let d = UploadResourceDescriptor(
            source: .init(kind: .photoLibraryAsset, identifier: "compound", resource: .livePairedVideo),
            fileURL: file.fileURL, filename: file.filename, fileSize: file.fileSize,
            modificationDate: file.modificationDate, mainRemoteLinkID: "main",
            backupRevision: .init(date: file.modificationDate))
        checker.linkVisibilityByID["main"] = .init(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let content = "ch(\(fakeSHA1Hex(seed: file.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            activeRow("video", contentHash: content, name: "IMG_1.MOV")
        ]
        for isDraft in [true, false] {
            checker.linkVisibilityByID["video"] = .init(
                isActive: false, mainPhotoLinkID: "main", hasExplicitState: isDraft, trashTime: 1,
                hasExplicitPhotoState: isDraft, isExplicitDraft: isDraft)
            await assertWaitsForTheRemoteCopy(d)
            XCTAssertNil(store.record(for: d.source)?.outcome)
            let answer = try await pipeline.remoteCommitObsolescence(
                linkID: "video", expectedMainLinkID: nil, isSecondary: true)
            XCTAssertNil(answer)
        }
        checker.linkVisibilityByID["video"] = .init(
            isActive: true, mainPhotoLinkID: "main", hasExplicitState: true)
        let recovered = try await pipeline.resolve(d)
        XCTAssertEqual(recovered.decision, .skip(.activeDuplicate, remoteLinkID: "video"))

        typealias Answer = UploadRemoteCommitObsolescence
        let cases: [(String, Bool, Answer?, Bool)] = [
            ("main", true, nil, true), ("other", true, .moved, false),
            ("main", false, .deleted, false), ("other", false, nil, false),
        ]
        for (role, active, result, backedUp) in cases {
            let link = RemoteLinkVisibility(
                isActive: active, mainPhotoLinkID: role, hasExplicitState: true, trashTime: active ? nil : 1)
            checker.linkVisibilityByID["video"] = link
            for (parent, expected) in [("main" as String?, result), (nil, Answer.presentWithoutMainBinding)] {
                let answer = try await pipeline.remoteCommitObsolescence(
                    linkID: "video", expectedMainLinkID: parent, isSecondary: true)
                XCTAssertEqual(answer, expected)
            }
            let current = try await pipeline.confirmsCurrentBackup(mainLinkID: "main", relatedLinkIDs: ["video"])
            XCTAssertEqual(current, backedUp)
        }
        let draft = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, isExplicitDraft: true)
        let links = ["main": draft]
        var active = draft
        active.isExplicitDraft = false
        var child = draft
        child.mainPhotoLinkID = "main"
        for root in [active, draft, child, RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil)] {
            let pair = ["main": root, "video": child]
            XCTAssertEqual(pair.confirmsBackup(main: "main", related: ["video"]), root.rootCopyAnswer == .activeMain)
        }
        XCTAssertFalse(links.confirmsBackup(main: "main", related: []))
        XCTAssertTrue(links.confirmsBackup(main: "main", related: [], rejectDraftMain: false))
        XCTAssertFalse(links.confirmsBackup(main: "main", related: ["main"], rejectDraftMain: false))
    }

    func testAutomaticSecondaryReadsItsRoleThroughTheBackupProofRoute() async throws {
        let file = descriptor(path: "/photos/IMG_1.MOV")
        let d = UploadResourceDescriptor(
            source: .init(kind: .photoLibraryAsset, identifier: "compound", resource: .livePairedVideo),
            fileURL: file.fileURL, filename: file.filename, fileSize: file.fileSize,
            modificationDate: file.modificationDate, mainRemoteLinkID: "main",
            backupRevision: .init(date: file.modificationDate))
        checker.linkVisibilityByID["main"] = .init(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let content = "ch(\(fakeSHA1Hex(seed: file.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            activeRow("video", contentHash: content, name: "IMG_1.MOV")
        ]
        checker.linkVisibilityByID["video"] = .init(
            isActive: true, mainPhotoLinkID: "main", hasExplicitState: true)
        let proofRead = AsyncTestSignal()
        checker.onBackupProofLookup = { links in if links == ["video"] { proofRead.fire() } }

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "video"))
        XCTAssertTrue(proofRead.hasFired)
    }

    func testKnownUploadedResourceRevalidationKeepsIncompleteAbsenceUnknown() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        try await pipeline.recordUploaded(d, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "known")
        checker.remoteItemsByContentHash[first.identity.contentHash] = nil
        let result = try await pipeline.revalidateKnownRemote(d)
        XCTAssertNil(result, "an active-index miss and incomplete metadata are not a deletion")
    }

    func testKnownUploadedResourceRevalidationKeepsCompleteMetadataAbsenceUnknown() async throws {
        checker.deletionMetadata = .init(states: [:], complete: true)
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        try await pipeline.recordUploaded(
            d,
            identity: first.identity,
            remoteVolumeID: "vol",
            remoteLinkID: "uploaded-link"
        )
        checker.remoteItemsByContentHash[first.identity.contentHash] = nil

        let decision = try await pipeline.revalidateKnownRemote(d)

        XCTAssertNil(decision, "no verified all-state ContentHash query exists")
        XCTAssertEqual(checker.invalidateCallCount, 1)
        XCTAssertEqual(checker.findCallCount, 2, "revalidation must bypass the manifest and query current name state")
        XCTAssertEqual(checker.contentFindCallCount, 2, "a name miss must consult the refreshed active-content index")
    }

    func testKnownUploadedResourceRevalidationReturnsCurrentTrashState() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        try await pipeline.recordUploaded(
            d,
            identity: first.identity,
            remoteVolumeID: "vol",
            remoteLinkID: "uploaded-link"
        )
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            RemotePhotoDuplicate(
                nameHash: first.identity.nameHash,
                contentHash: first.identity.contentHash,
                linkState: .trashed,
                linkID: "uploaded-link"
            )
        ]

        let decision = try await pipeline.revalidateKnownRemote(d)

        XCTAssertEqual(decision, .skip(.trashedDuplicate, remoteLinkID: "uploaded-link"))
        XCTAssertEqual(checker.contentFindCallCount, 1, "an exact trash result needs no account-wide fallback")
    }

    func testTrashedDuplicateKeepsItsLinkForRestoreWithoutProvingAnUpload() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)", contentHash: contentHash, linkState: .trashed, linkID: "trash-link")
        ]

        let first = try await pipeline.resolve(d)
        XCTAssertEqual(first.decision, .skip(.trashedDuplicate, remoteLinkID: "trash-link"))
        let saved = try XCTUnwrap(store.record(for: d.source))
        XCTAssertEqual(saved.remoteLinkID, "trash-link", "Restore needs the exact trashed link")
        XCTAssertFalse(saved.provesUpload)
        XCTAssertTrue(
            store.trustedRecords(contentHash: contentHash, hashKeyEpoch: saved.hashKeyEpoch, limit: 10).isEmpty)
        XCTAssertTrue(try XCTUnwrap(store.sources(withRemoteLinkID: "trash-link")).isEmpty)

        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let calls = checker.findCallCount
        let next = try await pipeline.resolve(d)
        XCTAssertEqual(next.decision, .skip(.trashedDuplicate, remoteLinkID: "trash-link"))
        XCTAssertGreaterThan(checker.findCallCount, calls, "a new run must recheck the server")
        let revalidated = try await pipeline.revalidateKnownRemote(d)
        XCTAssertNil(revalidated, "the uploaded-copy revalidation path must reject a trashed manifest row")
    }

    func testKnownTrashRechecksNameEvidenceWithinTheSamePipelineView() async throws {
        let d = descriptor()
        let probe = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[probe.identity.nameHash] = [
            .init(
                nameHash: probe.identity.nameHash, contentHash: probe.identity.contentHash,
                linkState: .trashed, linkID: "fresh-trash")
        ]
        let fresh = try await pipeline.resolve(d)
        XCTAssertEqual(fresh.decision, .skip(.trashedDuplicate, remoteLinkID: "fresh-trash"))
        let saved = try XCTUnwrap(store.record(for: d.source))
        let before = checker.nameLookupAttemptCount

        checker.remoteItemsByNameHash[probe.identity.nameHash] = []
        let vanished = try await pipeline.resolve(d)
        XCTAssertEqual(vanished.decision, .skip(.deletedRemotely, remoteLinkID: "fresh-trash"))
        XCTAssertEqual(checker.nameLookupAttemptCount, before + 1, "cached trash is not fresh evidence")
        XCTAssertFalse(vanished.decision.uploadsBytes)
        let retained = try XCTUnwrap(store.record(for: d.source))
        XCTAssertEqual(retained.source, saved.source)
        XCTAssertEqual(retained.sha1Hex, saved.sha1Hex)
        XCTAssertEqual(retained.nameHash, saved.nameHash)
        XCTAssertEqual(retained.contentHash, saved.contentHash)
        XCTAssertEqual(retained.hashKeyEpoch, saved.hashKeyEpoch)
        XCTAssertEqual(retained.outcome, saved.outcome)
        XCTAssertEqual(retained.remoteLinkID, saved.remoteLinkID)
    }

    func testVanishedKnownTrashStaysDeletedWithoutUploadAndStillFindsActiveCopies() async throws {
        let d = descriptor()
        let probe = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        var saved = try XCTUnwrap(store.record(for: d.source))
        saved.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
        saved.remoteLinkID = "trash-link"
        XCTAssertTrue(store.upsert(saved))

        for legacyWithoutLink in [false, true] {
            saved.remoteLinkID = legacyWithoutLink ? nil : "trash-link"
            XCTAssertTrue(store.upsert(saved))
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
            for _ in 0..<2 {
                let vanished = try await pipeline.resolve(d)
                XCTAssertEqual(vanished.decision, .skip(.deletedRemotely, remoteLinkID: saved.remoteLinkID))
                XCTAssertFalse(vanished.decision.uploadsBytes, "a vanished trash entry never revokes a known deletion")
                XCTAssertEqual(store.record(for: d.source)?.outcome, saved.outcome)
                XCTAssertEqual(store.record(for: d.source)?.remoteLinkID, saved.remoteLinkID)
                await pipeline.uploadDidFail(d)
                await pipeline.invalidateCachedRemoteState()
            }
        }

        checker.remoteItemsByContentHash[probe.identity.contentHash] = RemotePhotoDuplicate(
            nameHash: "other-name", contentHash: probe.identity.contentHash, linkState: .active, linkID: "active-copy")
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let active = try await pipeline.resolve(d)
        XCTAssertEqual(active.decision, .skip(.activeDuplicate, remoteLinkID: "active-copy"))
        XCTAssertTrue(try XCTUnwrap(store.record(for: d.source)).provesUpload)
        XCTAssertEqual(store.record(for: d.source)?.remoteLinkID, "active-copy")
    }

    func testPrimeQueriesLegacyTrashRowsAndHydratesTheirRestoreLink() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        var legacy = try XCTUnwrap(store.record(for: d.source))
        legacy.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: .trashed, linkID: "recoverable-trash")
        ]
        for knownLink in [nil, "old-trash"] as [String?] {
            legacy.remoteLinkID = knownLink
            XCTAssertTrue(store.upsert(legacy))
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
            let before = checker.findCallCount
            await pipeline.prime([d])
            XCTAssertGreaterThan(checker.findCallCount, before, "a trash row never skips the fresh name lookup")
            let result = try await pipeline.resolve(d)
            XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "recoverable-trash"))
            XCTAssertEqual(store.record(for: d.source)?.remoteLinkID, "recoverable-trash")
            XCTAssertFalse(try XCTUnwrap(store.record(for: d.source)).provesUpload)
        }
    }

    func testKnownTrashFactDoesNotApplyToAChangedFileIdentity() async throws {
        let d = descriptor()
        _ = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        var saved = try XCTUnwrap(store.record(for: d.source))
        saved.outcome = UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue
        saved.remoteLinkID = "old-trash"
        XCTAssertTrue(store.upsert(saved))
        let changed = descriptor(size: d.fileSize + 1)
        let result = try await pipeline.resolve(changed)
        XCTAssertEqual(result.decision, .upload, "the known deletion belongs only to the exact cached file identity")
        await pipeline.uploadDidFail(changed)
    }

    func testMissingStateInAContentResultCannotBecomeADeletedPhoto() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByContentHash[first.identity.contentHash] = .init(
            nameHash: "other-name", contentHash: first.identity.contentHash, linkState: nil, linkID: "unknown")
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let waits = PhotoDiagnostics.shared.counter("upload.stateUnknownAfterRead")

        // The copy stays unknown, so the photo waits for it, counts the wait and records no deletion (#1678).
        await assertWaitsForTheRemoteCopy(d)
        XCTAssertNotEqual(store.record(for: d.source)?.outcome, "duplicateTrashed")
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.stateUnknownAfterRead"), waits + 1)
    }

    /// A content row without a state and with an empty link names no copy that a read could prove or wait for: it
    /// keeps the unknown answer that parks, as an active row without a link does (#1677, #1678).
    func testAContentRowWithoutAStateAndWithAnEmptyLinkParks() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByContentHash[first.identity.contentHash] = .init(
            nameHash: "other-name", contentHash: first.identity.contentHash, linkState: nil, linkID: "")
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let waits = PhotoDiagnostics.shared.counter("upload.stateUnknownAfterRead")

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.inconsistentRemoteState, remoteLinkID: ""))
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.stateUnknownAfterRead"), waits)
        XCTAssertNotEqual(store.record(for: d.source)?.outcome, "duplicateTrashed")
    }

    /// A duplicate row whose LinkState the server left out is resolved by one bounded state read: a proven
    /// active copy settles as backed up, with the same checks as the ordinary activeDuplicate path (#1609).
    func testUnknownLinkStateRowSettlesAsBackedUpWhenOneStateReadProvesTheActiveCopy() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "unfinished-other-device")
        ]
        checker.linkVisibilityByID["unfinished-other-device"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "unfinished-other-device"))
        XCTAssertFalse(result.decision.uploadsBytes, "a proven remote copy never uploads a second time")
        XCTAssertEqual(
            store.record(for: d.source)?.outcome, UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)
        XCTAssertEqual(store.record(for: d.source)?.remoteLinkID, "unfinished-other-device")
    }

    /// An explicit trash behind the unknown state stays the person's deletion.
    func testUnknownLinkStateRowWithAnExplicitTrashStaysATrashedDuplicate() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "trashed-copy")
        ]
        checker.linkVisibilityByID["trashed-copy"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1_700_000_000,
            hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.trashedDuplicate, remoteLinkID: "trashed-copy"))
        XCTAssertEqual(
            store.record(for: d.source)?.outcome, UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue)
    }

    /// A non-final link (for example another device's unfinished upload) is unknown, exactly like in the
    /// activeDuplicate path: the row waits behind it and is never taken over and never uploaded twice (#1609).
    func testUnknownLinkStateRowOfANonFinalLinkWaits() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "non-final-link", clientUID: "other-device")
        ]
        checker.linkVisibilityByID["non-final-link"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(
            store: store, hasher: hasher, checker: checker, currentClientUID: "this-device")

        await assertWaitsForTheRemoteCopy(d)
        XCTAssertEqual(store.record(for: d.source)?.outcome, nil, "a wait never records a backup")
    }

    /// State 2 without a Trashed timestamp and an own clientUID must not give .uploadReplacingDraft:
    /// the answer is unknown, so the row waits (#1609 review F2).
    func testAStateTwoWithoutTrashedOfAnOwnClientUIDNeverReplacesTheDraft() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "state-two-own", clientUID: "this-device")
        ]
        // State 2 (trashed state) without the Trashed timestamp: non-active, explicit, no trashTime.
        checker.linkVisibilityByID["state-two-own"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(
            store: store, hasher: hasher, checker: checker, currentClientUID: "this-device")

        // The check waits instead of returning a decision, so it can never replace the draft.
        await assertWaitsForTheRemoteCopy(d)
        XCTAssertEqual(store.record(for: d.source)?.outcome, nil, "an unknown state never records a backup")
    }

    /// Cancellation during the state read of an unknown-state row propagates and leaves the row unchanged.
    func testCancellationDuringTheStateReadOfAnUnknownLinkStateRowPropagates() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "cancelled-read")
        ]
        checker.linkVisibilityError = URLError(.cancelled)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        do {
            _ = try await pipeline.resolve(d)
            XCTFail("cancellation during the state read must propagate")
        } catch {
            XCTAssertTrue(UploadError.isCancellation(error), "cancellation must propagate, got \(error)")
        }
        XCTAssertEqual(store.record(for: d.source)?.outcome, nil, "a cancelled read never records a backup")
        XCTAssertEqual(store.record(for: d.source)?.remoteLinkID, nil)
    }

    /// A state read that the network or a temporary Proton failure interrupts fails the check with its own error, so
    /// the backup retries it as such and never reports the copy as not final (#1627).
    func testATransientFailureOfTheStateReadOfAnUnknownLinkStateRowFailsTheCheck() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "unreadable-copy")
        ]
        for failure: any Error in [
            URLError(.notConnectedToInternet), UploadError.retryableBackend(code: 503, message: "busy"),
        ] {
            checker.linkVisibilityError = failure
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
            do {
                let result = try await pipeline.resolve(d)
                XCTFail("the read failure must fail the check, got \(result.decision)")
            } catch {
                let propagated: Bool
                if case UploadError.retryableBackend = error {
                    propagated = true
                } else {
                    propagated = BackupSyncRunner.isTransientNetwork(error)
                }
                XCTAssertTrue(propagated, "the original error propagates, got \(error)")
            }
            XCTAssertEqual(store.record(for: d.source)?.outcome, nil, "a failed read never records a backup")
        }
    }

    /// Another failure of the state read proves nothing either, so the photo waits for the copy like for every other
    /// unproven row, instead of parking as an unknown answer that uses up its attempts (#1673). The failure counts in
    /// the diagnostics and in the support export, and a later check of the same photo runs at once.
    func testAnotherFailureOfTheStateReadOfAnUnknownLinkStateRowWaitsForTheCopy() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "unreadable-copy")
        ]
        let failures: [any Error] = [
            UploadError.internalFailure(.linkVisibilityIncomplete), UploadError.backend("unexpected answer"),
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "unexpected answer")),
        ]
        for failure in failures {
            checker.linkVisibilityError = failure
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
            let before = PhotoDiagnostics.shared.counter("upload.omittedStateReadFailed")

            await assertWaitsForTheRemoteCopy(d)
            await assertWaitsForTheRemoteCopy(d)

            XCTAssertEqual(
                PhotoDiagnostics.shared.counter("upload.omittedStateReadFailed"), before + 2, "\(failure)")
            XCTAssertEqual(
                PhotoDiagnostics.shared.supportSnapshot().counters["upload.omittedStateReadFailed"], before + 2,
                "the support export carries the failed reads")
            XCTAssertEqual(store.record(for: d.source)?.outcome, nil, "an unproven read never records a backup")
        }
    }

    /// A row without LinkState and without a link (nil or empty) cannot be read. The photo waits for the copy without a
    /// state read, instead of parking as an unknown answer (#1673); the support export counts both kinds of link.
    func testAnUnknownLinkStateRowWithoutALinkWaitsWithoutAStateRead() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        for link in [nil, ""] as [String?] {
            checker.remoteItemsByNameHash[first.identity.nameHash] = [
                .init(
                    nameHash: first.identity.nameHash, contentHash: first.identity.contentHash, linkState: nil,
                    linkID: link)
            ]
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
            let reads = checker.linkVisibilityCallCount
            let unlinked = PhotoDiagnostics.shared.counter("upload.omittedStateWithoutLink")

            await assertWaitsForTheRemoteCopy(d)

            XCTAssertEqual(
                checker.linkVisibilityCallCount, reads, "no read without a link: \(String(describing: link))")
            XCTAssertEqual(
                PhotoDiagnostics.shared.counter("upload.omittedStateWithoutLink"), unlinked + 1,
                "\(String(describing: link))")
            XCTAssertEqual(store.record(for: d.source)?.outcome, nil)
        }
        XCTAssertNotNil(PhotoDiagnostics.shared.supportSnapshot().counters["upload.omittedStateWithoutLink"])
    }

    /// A row without a link does not hide another row without LinkState: the check reads the other row first, in
    /// either order. A copy that the read proves settles the photo; an unproven one keeps it waiting (#1673).
    func testAnUnknownLinkStateRowWithoutALinkLetsAProvenSiblingSettleInEitherOrder() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        let identity = first.identity
        let unlinked = RemotePhotoDuplicate(
            nameHash: identity.nameHash, contentHash: identity.contentHash, linkState: nil, linkID: nil)
        let linked = RemotePhotoDuplicate(
            nameHash: identity.nameHash, contentHash: identity.contentHash, linkState: nil, linkID: "sibling")
        for rows in [[unlinked, linked], [linked, unlinked]] {
            checker.remoteItemsByNameHash[identity.nameHash] = rows
            checker.linkVisibilityByID["sibling"] = RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

            let settled = try await pipeline.resolve(d)

            XCTAssertEqual(settled.decision, .skip(.activeDuplicate, remoteLinkID: "sibling"), "\(rows.map(\.linkID))")

            checker.linkVisibilityByID["sibling"] = RemoteLinkVisibility(
                isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true,
                isExplicitDraft: true)
            store.forgetRemoteLinks(["sibling"], of: d.source)
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

            await assertWaitsForTheRemoteCopy(d)

            // A sibling that the read proves final elsewhere leaves the rows; the row without a link then decides
            // alone and waits, it is never ignored.
            checker.linkVisibilityByID["sibling"] = RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: "another-photo", hasExplicitState: true, hasExplicitPhotoState: true)
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

            await assertWaitsForTheRemoteCopy(d)
        }
    }

    /// An active row with an empty link names no copy that a read could prove: it never counts as the backup, and
    /// the photo neither uploads nor records a link (#1677).
    func testAnActiveRowWithAnEmptyLinkNeverSettlesThePhoto() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash, linkState: .active,
                linkID: "")
        ]
        checker.linkVisibilityByID[""] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.inconsistentRemoteState, remoteLinkID: nil))
        XCTAssertFalse(store.record(for: d.source)?.provesUpload ?? false)
        XCTAssertNil(store.record(for: d.source)?.remoteLinkID)
    }

    /// A failed read of one row does not hide a sibling row that the same check proves active: the photo settles.
    func testAFailedReadNextToASiblingThatTheReadProvesActiveSettlesThePhoto() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        let identity = first.identity
        checker.remoteItemsByNameHash[identity.nameHash] = ["proven", "unreadable"].map {
            RemotePhotoDuplicate(
                nameHash: identity.nameHash, contentHash: identity.contentHash, linkState: nil, linkID: $0)
        }
        checker.linkVisibilityByID["proven"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let checker = try XCTUnwrap(checker)
        // The first read (the proven row) answers; the second (the other row) fails.
        checker.onVisibilityLookup = {
            if checker.linkVisibilityCallCount >= 1 {
                checker.linkVisibilityError = UploadError.internalFailure(.linkVisibilityIncomplete)
            }
        }
        let failures = PhotoDiagnostics.shared.counter("upload.omittedStateReadFailed")

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "proven"))
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.omittedStateReadFailed"), failures + 1)
    }

    /// An active row of this name and these bytes wins over a row without LinkState. Without a link it stays the
    /// unknown answer that parks, as before (#1673 changes only rows without LinkState).
    func testAnActiveRowWithoutALinkStillParksNextToAnUnknownLinkStateRowWithoutALink() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        let identity = first.identity
        checker.remoteItemsByNameHash[identity.nameHash] = [
            .init(nameHash: identity.nameHash, contentHash: identity.contentHash, linkState: nil, linkID: nil),
            .init(nameHash: identity.nameHash, contentHash: identity.contentHash, linkState: .active, linkID: nil),
        ]
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.inconsistentRemoteState, remoteLinkID: nil))
    }

    /// The debug line of an unknown answer holds booleans, an outcome and an error class only: never a link, a hash or
    /// the text of an error. An error that is no enumeration names its domain and code.
    func testTheNoteOfAnUnknownAnswerHoldsBooleansAndAnErrorClassOnly() {
        let note = UploadInconsistentAnswerNote(
            omittedStateReadFailed: true, linkIDPresent: false, stateReadRan: true,
            readError: "internalFailure.linkVisibilityIncomplete", outcome: .waits)
        XCTAssertEqual(
            note.fields,
            [
                "omittedStateReadFailed": "1", "linkIDPresent": "0", "stateReadRan": "1",
                "readError": "internalFailure.linkVisibilityIncomplete", "outcome": "waits",
            ])
        let parks = UploadInconsistentAnswerNote(
            omittedStateReadFailed: false, linkIDPresent: true, stateReadRan: false, readError: nil, outcome: .parks)
        XCTAssertEqual(parks.fields["readError"], "none")
        XCTAssertEqual(parks.fields["outcome"], "parks")
        // A wait after the related list and the read of a copy disagreed has its own outcome (#1657).
        var conflict = note
        conflict.outcome = .waitsRoleConflict
        XCTAssertEqual(conflict.fields["outcome"], "waits-role-conflict")
        // A wait on a copy that the check made unknown after its own read has its own outcome too (#1678).
        conflict.outcome = .waitsUnknownAfterRead
        XCTAssertEqual(conflict.fields["outcome"], "waits-unknown-after-read")

        let secret = "link-123 hash-abc"
        let classes: [(any Error, String)] = [
            (UploadError.internalFailure(.linkVisibilityIncomplete), "internalFailure.linkVisibilityIncomplete"),
            (UploadError.backend(secret), "UploadError.backend"),
            (
                DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: secret)),
                "DecodingError.dataCorrupted"
            ),
            (URLError(.badServerResponse), "NSURLErrorDomain.-1011"),
            (ProbeError.apiError(code: 2501, message: secret), "ProbeError.apiError.2501"),
            (ProbeError.closed, "ProbeError.closed"),
            (DescribedError.closed, "DescribedError"),
        ]
        for (error, expected) in classes {
            XCTAssertEqual(UploadInconsistentAnswerNote.errorClass(of: error), expected)
        }
        // A payload that is no integer never reaches the line, also inside a value of an internal failure.
        XCTAssertEqual(UploadInconsistentAnswerNote.caseName(of: ProbePayload.text(secret)), "text")
        XCTAssertEqual(UploadInconsistentAnswerNote.caseName(of: ProbePayload.code(7)), "code.7")
        XCTAssertNil(
            UploadInconsistentAnswerNote.caseName(of: DescribedError.closed), "a description can hold any text")
        XCTAssertNil(UploadInconsistentAnswerNote.caseName(of: secret), "no enumeration")
    }

    /// A value of the shape that a future internal failure could carry.
    private enum ProbePayload {
        case text(String)
        case code(Int)
    }

    /// An error whose description holds text.
    private enum DescribedError: Error, CustomStringConvertible {
        case closed
        var description: String { "link-123 hash-abc" }
    }

    /// An error of the shape of `ProtonAuthError`: an API code with a message, and a case without values.
    private enum ProbeError: Error {
        case apiError(code: Int, message: String)
        case closed
    }

    /// Same name but different bytes is a different photo: it uploads and never settles on the other row.
    func testUnknownLinkStateRowWithDifferentContentNeverSettles() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: "ch(other-bytes)",
                linkState: nil, linkID: "other-photo")
        ]
        checker.linkVisibilityByID["other-photo"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .upload)
    }

    /// An active copy that is not a main photo (a related file of another photo) proves no root backup. The read is
    /// final, so the row leaves the rows exactly as the same answer with an explicit LinkState does, and the photo
    /// uploads as itself; it never settles on the other photo's file (#1627).
    func testUnknownLinkStateRowOfARelatedFileDoesNotSettleARoot() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.linkVisibilityByID["related-file"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "some-main", hasExplicitState: true, hasExplicitPhotoState: true)
        for state: RemotePhotoDuplicate.LinkState? in [nil, .active] {
            checker.remoteItemsByNameHash[first.identity.nameHash] = [
                .init(
                    nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                    linkState: state, linkID: "related-file")
            ]
            pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

            let result = try await pipeline.resolve(d)
            await pipeline.uploadDidFail(d)

            XCTAssertEqual(result.decision, .upload, "the same answer decides alike: \(String(describing: state))")
            XCTAssertNotEqual(
                store.record(for: d.source)?.outcome, UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)
        }
    }

    /// A link that the photos-share state read does not answer (another volume/share, a gone link, or a link that is
    /// invisible for a short time) never settles the row and proves nothing, so the row waits (#1627).
    func testUnknownLinkStateRowThatTheShareReadDoesNotAnswerNeverSettles() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "ghost-link")
        ]
        // No linkVisibilityByID entry: the share-scoped read answers without this link.
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        await assertWaitsForTheRemoteCopy(d)
        XCTAssertEqual(store.record(for: d.source)?.outcome, nil, "an unanswered read never records a backup")
    }

    /// An answer that leaves out the State proves nothing, also for a root whose answer carries the photo data: the
    /// row waits (#1627).
    func testUnknownLinkStateRowWhoseReadOmitsTheStateWaits() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "stateless")
        ]
        checker.linkVisibilityByID["stateless"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: false, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        await assertWaitsForTheRemoteCopy(d)
        XCTAssertEqual(store.record(for: d.source)?.outcome, nil)
    }

    /// The first row without a state can be another device's unfinished upload while a second row with the same name
    /// and bytes is a complete main photo: every such row is read, and the second settles the photo (#1627).
    func testASecondUnknownLinkStateRowThatProvesAnActiveMainSettlesThePhoto() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "unfinished"),
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "complete"),
        ]
        checker.linkVisibilityByID["unfinished"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        checker.linkVisibilityByID["complete"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "complete"))
        XCTAssertEqual(store.record(for: d.source)?.remoteLinkID, "complete")
    }

    /// Two rows without a state that both stay unproven keep the photo waiting: neither row leaves the list, so the
    /// photo never uploads past them (#1627).
    func testTwoUnprovenUnknownLinkStateRowsKeepThePhotoWaiting() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "unfinished"),
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "unanswered"),
        ]
        checker.linkVisibilityByID["unfinished"] = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)

        await assertWaitsForTheRemoteCopy(d)
        XCTAssertEqual(store.record(for: d.source)?.outcome, nil)
        XCTAssertEqual(checker.linkVisibilityCallCount, 2, "each row without a state is read once")
    }

    /// A `CancellationError` and a check whose task is cancelled during the state read both end the check as a
    /// cancellation, never as a wait or a decision (#1627).
    func testACancellationDuringTheStateReadOfAnUnknownLinkStateRowPropagatesInEachForm() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        await pipeline.uploadDidFail(d)
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            .init(
                nameHash: first.identity.nameHash, contentHash: first.identity.contentHash,
                linkState: nil, linkID: "cancelled-read")
        ]
        checker.linkVisibilityByID["cancelled-read"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)

        checker.linkVisibilityError = CancellationError()
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        do {
            let result = try await pipeline.resolve(d)
            XCTFail("a CancellationError must propagate, got \(result.decision)")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }

        checker.linkVisibilityError = nil
        let checks = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let holder = CancellableTaskHolder()
        checker.onVisibilityLookup = { holder.cancel() }
        let task = Task { try await checks.resolve(d) }
        holder.set(task)
        do {
            let result = try await task.value
            XCTFail("a cancelled check must propagate, got \(result.decision)")
        } catch {
            XCTAssertTrue(UploadError.isCancellation(error), "got \(error)")
        }
        checker.onVisibilityLookup = nil
        XCTAssertEqual(store.record(for: d.source)?.outcome, nil, "a cancelled read never records a backup")
    }

    /// `prime` reads the state of the rows without a state together with the active rows, so the check of each root
    /// reuses that read instead of one request per row (#1627).
    func testPrimeReadsTheStateOfUnknownLinkStateRowsInItsBatch() async throws {
        let photos = (1...3).map { descriptor(path: "/photos/IMG_\($0).HEIC") }
        var identities: [UploadIdentity] = []
        for photo in photos {
            identities.append(try await pipeline.resolve(photo).identity)
            await pipeline.uploadDidFail(photo)
        }
        for (index, identity) in identities.enumerated() {
            checker.remoteItemsByNameHash[identity.nameHash] = [
                .init(
                    nameHash: identity.nameHash, contentHash: identity.contentHash, linkState: nil,
                    linkID: "copy-\(index)")
            ]
            checker.linkVisibilityByID["copy-\(index)"] = RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        }
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        await pipeline.prime(photos)
        let primed = checker.linkVisibilityCallCount

        for (index, photo) in photos.enumerated() {
            let result = try await pipeline.resolve(photo)
            XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "copy-\(index)"))
        }

        XCTAssertEqual(primed, 1, "one batch reads every row without a state")
        XCTAssertEqual(checker.linkVisibilityCallCount, primed, "each check reuses the primed state")
    }

    /// Expects the check of `descriptor` to end with `failure`: by default the wait for a copy at Proton that is not
    /// final yet.
    private func assertWaitsForTheRemoteCopy(
        _ descriptor: UploadResourceDescriptor, failure: UploadError.InternalFailure = .remoteCopyNotFinal,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        await assertCheckFails(pipeline, descriptor, with: failure, file: file, line: line)
    }

    func testTrashedOutcomeIsRecordedButRecheckedEveryRun() async throws {
        let d = descriptor()
        let probe = try await pipeline.resolve(d)
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            RemotePhotoDuplicate(
                nameHash: "nh(IMG_1.HEIC)", contentHash: probe.identity.contentHash, linkState: .trashed,
                linkID: "link-t")
        ]
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let second = try await pipeline.resolve(d)
        XCTAssertEqual(second.decision, .skip(.trashedDuplicate, remoteLinkID: "link-t"))
        XCTAssertEqual(
            store.record(for: d.source)?.outcome, UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue)

        // Emptying the trash never authorizes another upload; only an explicit version decision can do that.
        checker.remoteItemsByNameHash = [:]
        let queriesBefore = checker.findCallCount
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let third = try await pipeline.resolve(d)
        XCTAssertEqual(third.decision, .skip(.deletedRemotely, remoteLinkID: "link-t"))
        XCTAssertGreaterThan(checker.findCallCount, queriesBefore)
    }

    func testConcurrentDifferentPhotosWithSameFilenameSerializeWithoutDedupingBytes() async throws {
        // Camera filenames repeat after a reset. Both photos must upload, but never concurrently
        // under one name because a live first upload would look like a stale draft to the second.
        let a = descriptor(path: "/a/IMG.jpg")
        let b = descriptor(path: "/b/IMG.jpg")
        let pipeline = self.pipeline!
        let ra = try await pipeline.resolve(a)
        XCTAssertEqual(ra.decision, .upload)

        let second = Task { try await pipeline.resolve(b) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(checker.findCallCount, 1, "second same-name item must wait behind the live upload")

        try await pipeline.recordUploaded(
            a,
            identity: ra.identity,
            remoteVolumeID: "vol",
            remoteLinkID: "first-link"
        )
        let rb = try await second.value
        XCTAssertEqual(rb.decision, .upload, "same filename with different bytes remains a new photo")
        XCTAssertEqual(checker.findCallCount, 1, "the first upload refreshes the shared cached name view")
        await pipeline.uploadDidFail(b)
    }

    func testConcurrentResolveOfSameSourceWaitsForFirstAttempt() async throws {
        let d = descriptor()
        let first = try await pipeline.resolve(d)
        XCTAssertEqual(first.decision, .upload)

        let pipeline = self.pipeline!
        let duplicateCall = Task { try await pipeline.resolve(d) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(checker.findCallCount, 1)

        try await pipeline.recordUploaded(
            d,
            identity: first.identity,
            remoteVolumeID: "vol",
            remoteLinkID: "first-link"
        )
        let second = try await duplicateCall.value
        XCTAssertEqual(second.decision, .skip(.knownFromManifest, remoteLinkID: "first-link"))
    }

    func testSettlingEarlierResourceRevisionPreservesTheLaterContentClaim() async throws {
        try await assertEarlierRevisionPreservesLaterClaim(.uploaded)
    }

    func testFailingEarlierResourceRevisionPreservesTheLaterContentClaim() async throws {
        try await assertEarlierRevisionPreservesLaterClaim(.failed)
    }

    func testReconcilingEarlierResourceRevisionPreservesTheLaterContentClaim() async throws {
        try await assertEarlierRevisionPreservesLaterClaim(.reconciliation)
    }

    private enum EarlierRevisionSettlement { case uploaded, failed, reconciliation }

    private func assertEarlierRevisionPreservesLaterClaim(_ settlement: EarlierRevisionSettlement) async throws {
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "edited-photo")
        let earlier = UploadResourceDescriptor(
            source: source, fileURL: URL(fileURLWithPath: "/earlier/original.HEIC"),
            filename: "original.HEIC", fileSize: 1_000, modificationDate: Date(timeIntervalSince1970: 100)
        )
        let later = UploadResourceDescriptor(
            source: source, fileURL: URL(fileURLWithPath: "/later/edited.jpg"),
            filename: "edited.jpg", fileSize: 2_000, modificationDate: Date(timeIntervalSince1970: 200)
        )
        let copy = descriptor(path: "/copy/renamed.jpg", size: 2_000)
        hasher.contentSeeds[later.fileURL.path] = "edited-bytes"
        hasher.contentSeeds[copy.fileURL.path] = "edited-bytes"
        let first = try await pipeline.resolve(earlier)
        let second = try await pipeline.resolve(later)
        XCTAssertEqual(first.decision, .upload)
        XCTAssertEqual(second.decision, .upload)
        switch settlement {
        case .uploaded:
            try await pipeline.recordUploaded(
                earlier, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "earlier-link"
            )
        case .failed:
            await pipeline.uploadDidFail(earlier)
        case .reconciliation:
            await pipeline.remoteCommitNeedsReconciliation(earlier)
        }

        let queriedBeforeSettlement = expectation(description: "copy must wait for the later resource revision")
        queriedBeforeSettlement.isInverted = true
        checker.onNameLookup = { hashes in
            if hashes.contains("nh(renamed.jpg)") { queriedBeforeSettlement.fulfill() }
        }
        let pipeline = self.pipeline!
        let copyTask = Task { try await pipeline.resolve(copy) }
        await fulfillment(of: [queriedBeforeSettlement], timeout: 0.2)

        try await pipeline.recordUploaded(
            later, identity: second.identity, remoteVolumeID: "vol", remoteLinkID: "later-link"
        )
        let result = try await copyTask.value
        XCTAssertEqual(result.decision, .skip(.knownFromManifest, remoteLinkID: "later-link"))
        if result.decision.uploadsBytes { await pipeline.uploadDidFail(copy) }
    }

    func testPrimeBatchesAtProtonSize() async throws {
        let descriptors = (0..<200).map { descriptor(path: "/photos/IMG_\($0).HEIC") }
        await pipeline.prime(descriptors)

        XCTAssertEqual(
            checker.findBatches.map(\.count).sorted(), [50, 150],
            "prime must chunk at Proton's 150-hash batch size")
        XCTAssertEqual(hasher.hashCount, 0, "prime must never hash file contents")
        XCTAssertEqual(
            checker.invalidateCallCount, 0,
            "lookahead refreshes must not discard and rebuild the account-wide content index")

        // Primed hashes are cache hits - resolving one must not add a query.
        let queriesAfterPrime = checker.findCallCount
        _ = try await pipeline.resolve(descriptors[0])
        XCTAssertEqual(checker.findCallCount, queriesAfterPrime)
    }

    func testDuplicateCheckFailureSurfacesAsError() async {
        checker.findError = UploadError.backend("duplicates endpoint down")
        do {
            _ = try await pipeline.resolve(descriptor())
            XCTFail("expected error")
        } catch {
            // resolve must throw - the manager surfaces this as a failed item, never a blind upload
        }
    }

    func testSDKExactMatchSafelyRecoversDetailedLookupFailure() async throws {
        checker.findError = UploadError.backend("duplicates endpoint down")
        checker.exactActiveDuplicates = [PhotoUID(volumeID: "vol", nodeID: "sdk-existing")]
        // The exact match proves the photo only when the state read names an explicit active main
        // photo; an answer without role data cannot adopt the skip (#876).
        checker.linkVisibilityByID["sdk-existing"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)

        let result = try await pipeline.resolve(descriptor())

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "sdk-existing"))
        XCTAssertEqual(checker.exactFindCallCount, 1)
        XCTAssertEqual(checker.contentFindCallCount, 0)
    }

    // MARK: - Root eligibility: a main photo never adopts a related file of another photo

    private func activeRow(
        _ linkID: String, contentHash: String, name: String = "IMG_1.HEIC"
    ) -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(nameHash: "nh(\(name))", contentHash: contentHash, linkState: .active, linkID: linkID)
    }

    func testAPrimaryNeverAdoptsTheManifestRowOfABurstFrame() async throws {
        hasher.contentSeeds["/photos/IMG_1.HEIC"] = "frame-bytes"
        let sha1 = fakeSHA1Hex(seed: "frame-bytes")
        let contentHash = "ch(\(sha1))"
        // This device uploaded the bytes as a frame of a burst. The content index also names related files.
        store.upsert(
            UploadIdentityRecord(
                source: .file(URL(fileURLWithPath: "/burst/IMG_0001.HEIC"), resource: .burstMember(ordinal: 1)),
                filename: "IMG_0002.HEIC", correctedName: "IMG_0002.HEIC", fileSize: 1000,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000), sha1Hex: sha1,
                nameHash: "nh(IMG_0002.HEIC)", contentHash: contentHash, hashKeyEpoch: checker.epoch,
                remoteVolumeID: "vol", remoteLinkID: "frame-link",
                outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue, updatedAt: Date()))
        checker.relatedLinkIDsByMainLinkID["burst-main"] = ["frame-link"]
        checker.remoteItemsByContentHash[contentHash] = activeRow("frame-link", contentHash: contentHash)

        let d = descriptor()
        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .upload, "a burst frame is no photo of its own")
        XCTAssertNil(store.record(for: d.source)?.remoteLinkID)
    }

    func testAFrameOfAReplacingSeriesEditNeverSkipsByItsRowUnderTheEarlierMain() async throws {
        let path = "/burst/IMG_0001.HEIC"
        let frame = UploadResourceDescriptor(
            source: .file(URL(fileURLWithPath: path), resource: .burstMember(ordinal: 1)),
            fileURL: URL(fileURLWithPath: path + "#IMG_0002.HEIC"), filename: "IMG_0002.HEIC", fileSize: 1000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000))
        let first = try await pipeline.resolve(frame.relatedTo(mainRemoteLinkID: "earlier-main"))
        XCTAssertEqual(first.decision, .upload)
        try await pipeline.recordUploaded(
            frame, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "frame-under-earlier-main")

        let settled = try await pipeline.resolve(frame.relatedTo(mainRemoteLinkID: "earlier-main"))
        XCTAssertEqual(settled.decision, .skip(.knownFromManifest, remoteLinkID: "frame-under-earlier-main"))

        // The edit of the main frame replaces the series: the frame belongs under the edited main photo now.
        let replacing = frame.relatedTo(mainRemoteLinkID: "edited-main", requiresRelatedMatch: true)
        let result = try await pipeline.resolve(replacing)

        XCTAssertEqual(result.decision, .upload, "the row names the copy under the replaced main photo")
        await pipeline.uploadDidFail(replacing)
    }

    func testAResolveKeepsTheLinkThatAMergeMovedItsRowToWhileItRan() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rebind-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = try XCTUnwrap(
            UploadIdentityManifestStore(
                url: directory.appendingPathComponent(UploadIdentityManifestStore.databaseFileName)))
        let store = RebindBeforeNextWriteStore(base: manifest)
        let pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let path = "/photos/IMG_1.HEIC"
        let video = UploadResourceDescriptor(
            source: .file(URL(fileURLWithPath: path), resource: .livePairedVideo),
            fileURL: URL(fileURLWithPath: path + "#IMG_1.MOV"), filename: "IMG_1.MOV", fileSize: 1000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000))
        let first = try await pipeline.resolve(video.relatedTo(mainRemoteLinkID: "duplicate-main"))
        XCTAssertEqual(first.decision, .upload)
        try await pipeline.recordUploaded(
            video, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "duplicate-video")

        // A merge of exact duplicates moves the row to the copy under the kept photo after this resolve read it.
        store.rebindBeforeNextWrite(
            [UploadRemoteLinkMove(from: "duplicate-video", to: "kept-video", contentHash: first.identity.contentHash)],
            hashKeyEpoch: checker.epoch)
        let replacing = video.relatedTo(mainRemoteLinkID: "kept-main", requiresRelatedMatch: true)
        let raced = try await pipeline.resolve(replacing)
        if raced.decision.uploadsBytes { await pipeline.uploadDidFail(replacing) }

        XCTAssertEqual(manifest.record(for: video.source)?.remoteLinkID, "kept-video")
        let next = try await pipeline.resolve(video.relatedTo(mainRemoteLinkID: "kept-main"))
        XCTAssertEqual(next.decision, .skip(.knownFromManifest, remoteLinkID: "kept-video"))
    }

    func testAResolveThatConfirmsTheLinkItReadKeepsTheLinkThatAMergeMovedItsRowTo() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rebind-confirm-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = try XCTUnwrap(
            UploadIdentityManifestStore(
                url: directory.appendingPathComponent(UploadIdentityManifestStore.databaseFileName)))
        let store = RebindBeforeNextWriteStore(base: manifest)
        let pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let path = "/photos/IMG_1.HEIC"
        let video = UploadResourceDescriptor(
            source: .file(URL(fileURLWithPath: path), resource: .livePairedVideo),
            fileURL: URL(fileURLWithPath: path + "#IMG_1.MOV"), filename: "IMG_1.MOV", fileSize: 1000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000))
        let first = try await pipeline.resolve(video.relatedTo(mainRemoteLinkID: "duplicate-main"))
        XCTAssertEqual(first.decision, .upload)
        try await pipeline.recordUploaded(
            video, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "duplicate-video")
        // The server still lists the copy under the duplicate as active, so the resolve confirms the link it read.
        checker.remoteItemsByNameHash[first.identity.nameHash] = [
            activeRow("duplicate-video", contentHash: first.identity.contentHash, name: "IMG_1.MOV")
        ]
        checker.relatedLinkIDsByMainLinkID["duplicate-main"] = ["duplicate-video"]

        // A merge of exact duplicates moves the row to the copy under the kept photo after this resolve read it.
        store.rebindBeforeNextWrite(
            [UploadRemoteLinkMove(from: "duplicate-video", to: "kept-video", contentHash: first.identity.contentHash)],
            hashKeyEpoch: checker.epoch)
        let confirming = video.relatedTo(mainRemoteLinkID: "duplicate-main", requiresRelatedMatch: true)
        let raced = try await pipeline.resolve(confirming)

        XCTAssertEqual(raced.decision, .skip(.activeDuplicate, remoteLinkID: "duplicate-video"))
        XCTAssertEqual(manifest.record(for: video.source)?.remoteLinkID, "kept-video")
    }

    func testAPrimaryUploadsWhenItsOnlyNameMatchIsTheOriginalUnderAnEditedPhoto() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [activeRow("original-link", contentHash: contentHash)]
        checker.relatedLinkIDsByMainLinkID["edited-main"] = ["original-link"]

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .upload, "the hidden original under an edit is no backup of this photo")
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
        await pipeline.uploadDidFail(d)
    }

    func testAPrimaryAdoptsTheMainPhotoWhenARelatedFileHasTheSameBytes() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [
            activeRow("frame-link", contentHash: contentHash), activeRow("main-link", contentHash: contentHash),
        ]
        checker.relatedLinkIDsByMainLinkID["burst-main"] = ["frame-link"]

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "main-link"))
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
        XCTAssertEqual(checker.contentFindCallCount, 0)
    }

    func testAPrimaryNeverAdoptsARelatedFileWhoseMetadataOmitsTheState() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        // The listing states the row active. The decoded metadata omits State but names the main photo, so the
        // role alone shows a related file of another photo.
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [activeRow("frame-link", contentHash: contentHash)]
        checker.linkVisibilityByID["frame-link"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: "burst-main", hasExplicitPhotoState: false)

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .upload, "a related file of another photo is no backup of this photo")
        XCTAssertNil(store.record(for: d.source)?.remoteLinkID)
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
        await pipeline.uploadDidFail(d)
    }

    func testAPrimaryUploadsWhenTheContentIndexNamesOnlyARelatedFile() async throws {
        hasher.contentSeeds["/photos/IMG_1.HEIC"] = "video-bytes"
        let contentHash = "ch(\(fakeSHA1Hex(seed: "video-bytes")))"
        checker.remoteItemsByContentHash[contentHash] = activeRow(
            "video-link", contentHash: contentHash, name: "IMG_9.MOV")
        checker.relatedLinkIDsByMainLinkID["live-main"] = ["video-link"]

        let d = descriptor()
        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .upload, "a paired video is no photo of its own")
        XCTAssertEqual(checker.contentFindCallCount, 1)
        await pipeline.uploadDidFail(d)
    }

    func testOneResolveReadsTheVisibilityOfALinkOnlyOnce() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [activeRow("frame-link", contentHash: contentHash)]
        checker.remoteItemsByContentHash[contentHash] = activeRow("frame-link", contentHash: contentHash)
        checker.relatedLinkIDsByMainLinkID["burst-main"] = ["frame-link"]

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .upload)
        XCTAssertEqual(checker.contentFindCallCount, 1)
        XCTAssertEqual(checker.linkVisibilityCallCount, 1, "the name rows and the content index name the same link")
        await pipeline.uploadDidFail(d)
    }

    func testAPrimaryWithoutAnActiveContentMatchReadsNoVisibility() async throws {
        let d = descriptor()
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [activeRow("other-photo", contentHash: "other-bytes")]

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .upload)
        XCTAssertEqual(checker.linkVisibilityCallCount, 0)
        await pipeline.uploadDidFail(d)
    }

    /// After a failed prime read, the role of a name row is unknown and the row stays listed. The state that is read
    /// again before the row counts also decides the role: a related file of another photo is no backup of a main
    /// photo (#879).
    func testAFailedPrimeReadCannotMakeARootAdoptARelatedFileByItsName() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [activeRow("original-link", contentHash: contentHash)]
        checker.relatedLinkIDsByMainLinkID["edited-main"] = ["original-link"]
        checker.linkVisibilityError = UploadError.backend("metadata endpoint down")
        await pipeline.prime([d])
        checker.linkVisibilityError = nil

        let result = try await pipeline.resolve(d)

        XCTAssertNotEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "original-link"))
        XCTAssertNotEqual(store.record(for: d.source)?.remoteLinkID, "original-link")
    }

    /// A name row counts as a backup only with a current state (#879). A failed read adopts nothing and writes no
    /// record; the next check reads the state again and decides by the role that it shows.
    func testAFailedStateReadOfANameRowAdoptsNothingAndTheRetryReadsTheRole() async throws {
        let d = descriptor()
        let contentHash = "ch(\(fakeSHA1Hex(seed: d.fileURL.path)))"
        checker.remoteItemsByNameHash["nh(IMG_1.HEIC)"] = [activeRow("original-link", contentHash: contentHash)]
        checker.relatedLinkIDsByMainLinkID["edited-main"] = ["original-link"]
        checker.linkVisibilityError = UploadError.backend("metadata endpoint down")

        do {
            let result = try await pipeline.resolve(d)
            XCTFail("A failed state read must not settle the photo: \(result.decision)")
        } catch {
            XCTAssertEqual(error as? UploadError, .backend("metadata endpoint down"))
        }
        XCTAssertNil(store.record(for: d.source)?.remoteLinkID)
        XCTAssertNil(store.record(for: d.source)?.outcome)
        await pipeline.uploadDidFail(d)

        checker.linkVisibilityError = nil
        let retry = try await pipeline.resolve(d)

        XCTAssertNotEqual(
            retry.decision, .skip(.activeDuplicate, remoteLinkID: "original-link"),
            "a related file of another photo is no backup of a main photo")
    }

    func testASecondaryAdoptsItsCopyUnderItsMainPhotoWithOneRoleRead() async throws {
        let video = UploadResourceDescriptor(
            source: .file(URL(fileURLWithPath: "/photos/IMG_1.HEIC"), resource: .livePairedVideo),
            fileURL: URL(fileURLWithPath: "/photos/IMG_1.MOV"), filename: "IMG_1.MOV", fileSize: 1000,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000), mainRemoteLinkID: "live-main")
        let contentHash = "ch(\(fakeSHA1Hex(seed: "/photos/IMG_1.MOV")))"
        checker.remoteItemsByNameHash["nh(IMG_1.MOV)"] = [
            activeRow("video-link", contentHash: contentHash, name: "IMG_1.MOV")
        ]
        checker.relatedLinkIDsByMainLinkID["live-main"] = ["video-link"]

        let result = try await pipeline.resolve(video)

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "video-link"))
        // The copy proves the video only through its role. One read answers it, also for a main photo in the trash.
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
        XCTAssertTrue(checker.relatedLookups.isEmpty)
    }

    func testTheSDKFallbackNeverAdoptsARelatedFileForAPrimary() async throws {
        checker.findError = UploadError.backend("duplicates endpoint down")
        checker.exactActiveDuplicates = [PhotoUID(volumeID: "vol", nodeID: "frame-link")]
        checker.linkVisibilityByID["frame-link"] = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: "burst-main")

        do {
            let result = try await pipeline.resolve(descriptor())
            XCTFail("expected the lookup error, got \(result.decision)")
        } catch {
            // Only a main photo proves the bytes. Without one, the item fails like any failed lookup.
        }
        XCTAssertEqual(checker.exactFindCallCount, 1)
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
    }

    /// The SDK fallback has no roles, so it cannot show the stack that holds a frame. The main photo of a series waits
    /// for the detailed rows instead of adopting a standalone copy with its name and bytes (#1716).
    func testTheSDKFallbackNeverDecidesForASeriesMainPhoto() async throws {
        checker.findError = UploadError.backend("duplicates endpoint down")
        checker.exactActiveDuplicates = [PhotoUID(volumeID: "vol", nodeID: "standalone")]
        checker.linkVisibilityByID["standalone"] = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil)
        let seriesMain = descriptor().withPhotoLibraryIdentity(
            identifier: nil, edited: false, seriesMemberSHA1Hex: [fakeSHA1Hex(seed: "frame")])

        do {
            let result = try await pipeline.resolve(seriesMain)
            XCTFail("expected the lookup error, got \(result.decision)")
        } catch {
            // The photo waits for the next check, like any failed lookup.
        }
        XCTAssertEqual(checker.exactFindCallCount, 0)
    }

    /// Stores a trusted primary row of another file with these bytes, as an earlier version wrote it.
    private func storePrimaryRow(_ path: String, linkID: String, seed: String, updatedAt: Date) {
        let sha1 = fakeSHA1Hex(seed: seed)
        store.upsert(
            UploadIdentityRecord(
                source: .file(URL(fileURLWithPath: path), resource: .primary),
                filename: "IMG_5.HEIC", correctedName: "IMG_5.HEIC", fileSize: 1000,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000), sha1Hex: sha1,
                nameHash: "nh(IMG_5.HEIC)", contentHash: "ch(\(sha1))", hashKeyEpoch: checker.epoch,
                remoteVolumeID: "vol", remoteLinkID: linkID,
                outcome: UploadIdentityManifestStore.Outcome.duplicateActive.rawValue, updatedAt: updatedAt))
    }

    func testAPrimaryNeverAdoptsALegacyPrimaryRowThatNamesARelatedFile() async throws {
        hasher.contentSeeds["/photos/IMG_1.HEIC"] = "frame-bytes"
        storePrimaryRow("/old/IMG_5.HEIC", linkID: "frame-link", seed: "frame-bytes", updatedAt: Date())
        checker.linkVisibilityByID["frame-link"] = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: "burst-main")

        let d = descriptor()
        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .upload, "a primary row of an earlier version proves no main photo")
        XCTAssertNil(store.record(for: d.source)?.remoteLinkID)
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
        await pipeline.uploadDidFail(d)
    }

    func testAPrimaryAdoptsTheMainPhotoOfALaterManifestRowWhenTheFirstNamesARelatedFile() async throws {
        hasher.contentSeeds["/photos/IMG_1.HEIC"] = "shared-bytes"
        storePrimaryRow(
            "/old/IMG_5.HEIC", linkID: "frame-link", seed: "shared-bytes", updatedAt: Date(timeIntervalSince1970: 1))
        storePrimaryRow(
            "/copy/IMG_5.HEIC", linkID: "main-link", seed: "shared-bytes", updatedAt: Date(timeIntervalSince1970: 2))
        checker.linkVisibilityByID["frame-link"] = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: "burst-main")
        checker.linkVisibilityByID["main-link"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)

        let result = try await pipeline.resolve(descriptor())

        XCTAssertEqual(result.decision, .skip(.knownFromManifest, remoteLinkID: "main-link"))
        XCTAssertEqual(checker.linkVisibilityCallCount, 1, "one read covers every row")
    }

    func testAPrimaryAdoptsTheMainPhotoWhenTheContentIndexNamesARelatedFileFirst() async throws {
        hasher.contentSeeds["/photos/IMG_1.HEIC"] = "shared-bytes"
        let contentHash = "ch(\(fakeSHA1Hex(seed: "shared-bytes")))"
        checker.contentMatchesByContentHash[contentHash] = [
            activeRow("frame-link", contentHash: contentHash, name: "IMG_9.HEIC"),
            activeRow("main-link", contentHash: contentHash, name: "IMG_8.HEIC"),
        ]
        checker.relatedLinkIDsByMainLinkID["burst-main"] = ["frame-link"]

        let result = try await pipeline.resolve(descriptor())

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "main-link"))
        XCTAssertEqual(checker.contentFindCallCount, 1)
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
    }

    func testAPrimaryAdoptsTheMainPhotoOfTheNinthManifestRowAfterEightRowsNameOneRelatedFile() async throws {
        hasher.contentSeeds["/photos/IMG_1.HEIC"] = "shared-bytes"
        for index in 0..<8 {
            storePrimaryRow(
                "/old/\(index)/IMG_5.HEIC", linkID: "frame-link", seed: "shared-bytes",
                updatedAt: Date(timeIntervalSince1970: TimeInterval(index)))
        }
        storePrimaryRow(
            "/copy/IMG_5.HEIC", linkID: "main-link", seed: "shared-bytes", updatedAt: Date(timeIntervalSince1970: 9))
        checker.linkVisibilityByID["frame-link"] = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: "burst-main")
        checker.linkVisibilityByID["main-link"] = RemoteLinkVisibility(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)

        let result = try await pipeline.resolve(descriptor())

        XCTAssertEqual(result.decision, .skip(.knownFromManifest, remoteLinkID: "main-link"))
        XCTAssertEqual(checker.linkVisibilityCallCount, 1, "a batch holds eight distinct links, not eight rows")
    }

    func testAPrimaryAdoptsTheMainPhotoThatTheContentIndexNamesAfterEightRelatedFiles() async throws {
        hasher.contentSeeds["/photos/IMG_1.HEIC"] = "shared-bytes"
        let contentHash = "ch(\(fakeSHA1Hex(seed: "shared-bytes")))"
        let frames = (0..<8).map { "frame-\($0)" }
        checker.contentMatchesByContentHash[contentHash] =
            frames.map { activeRow($0, contentHash: contentHash, name: "IMG_9.HEIC") }
            + [activeRow("main-link", contentHash: contentHash, name: "IMG_8.HEIC")]
        checker.relatedLinkIDsByMainLinkID["burst-main"] = Set(frames)

        let result = try await pipeline.resolve(descriptor())

        XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "main-link"))
        XCTAssertEqual(checker.contentFindCallCount, 1, "one consistent read of every candidate")
        XCTAssertEqual(checker.linkVisibilityCallCount, 2, "one read for each batch of candidates")
    }

    /// Plants one active same-content row for each of `count` roots, under their own names.
    private func rootsWithActiveTwins(_ count: Int) -> [UploadResourceDescriptor] {
        (0..<count).map { index in
            let root = descriptor(path: "/photos/IMG_\(index).HEIC")
            let contentHash = "ch(\(fakeSHA1Hex(seed: root.fileURL.path)))"
            checker.remoteItemsByNameHash["nh(IMG_\(index).HEIC)"] = [
                activeRow("link-\(index)", contentHash: contentHash, name: "IMG_\(index).HEIC")
            ]
            return root
        }
    }

    func testCancellationDuringPrimedVisibilityStopsBeforeTheNextBatch() async throws {
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, batchSize: 1)
        let roots = rootsWithActiveTwins(2)
        checker.onVisibilityLookup = { withUnsafeCurrentTask { $0?.cancel() } }
        let pipeline = try XCTUnwrap(self.pipeline)
        let priming = Task { await pipeline.prime(roots) }
        await priming.value
        XCTAssertEqual(checker.linkVisibilityCallCount, 1, "cancellation must prevent the next metadata batch")
        checker.onVisibilityLookup = nil
        do {
            _ = try await pipeline.resolve(roots[0])
            XCTFail("priming cancellation must reach the next resolve")
        } catch is CancellationError {}
        XCTAssertFalse(Task.isCancelled)
    }

    func testADeletionAfterLookaheadDoesNotSettleAFirstTimeBackup() async throws {
        let root = try XCTUnwrap(rootsWithActiveTwins(1).first).withBackupRevision(.init(rawValue: 1))
        await pipeline.prime([root])
        checker.linkVisibilityByID["link-0"] = .some(nil)
        do {
            _ = try await pipeline.resolve(root)
            XCTFail("The cached active copy vanished before the backup resolved")
        } catch UploadError.internalFailure(.remoteCopyNotFinal) {}
        XCTAssertNotEqual(store.record(for: root.source)?.remoteLinkID, "link-0")
    }

    func testTheSDKFallbackDoesNotAdoptACopyRemovedAfterLookahead() async throws {
        let primed = rootsWithActiveTwins(1)
        await pipeline.prime(primed)
        checker.linkVisibilityByID["link-0"] = .some(nil)
        checker.findError = UploadError.backend("duplicates endpoint down")
        checker.exactActiveDuplicates = [PhotoUID(volumeID: "vol", nodeID: "link-0")]
        let newRoot = descriptor(path: "/photos/another.heic").withBackupRevision(.init(rawValue: 1))

        do {
            let result = try await pipeline.resolve(newRoot)
            XCTFail("Expected the detailed lookup error, got \(result.decision)")
        } catch UploadError.backend("duplicates endpoint down") {}
        XCTAssertEqual(checker.exactFindCallCount, 1)
        XCTAssertNil(store.record(for: newRoot.source)?.remoteLinkID)
    }

    func testAmbiguousActiveRootCannotSettleOrUpload() async throws {
        let roots = rootsWithActiveTwins(2).map { $0.withBackupRevision(.init(rawValue: 1)) }
        checker.linkVisibilityByID["link-0"] = .init(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1)
        checker.linkVisibilityByID["link-1"] = .init(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: false)

        for root in roots {
            do {
                let result = try await pipeline.resolve(root)
                XCTFail("Ambiguous metadata cannot settle or upload: \(result.decision)")
            } catch UploadError.internalFailure(.remoteCopyNotFinal) {}
        }
    }

    func testAnAmbiguousContentMatchCannotAuthorizeBackup() async throws {
        let root = descriptor().withBackupRevision(.init(rawValue: 1))
        let sha1 = fakeSHA1Hex(seed: root.fileURL.path)
        checker.remoteItemsByContentHash["ch(\(sha1))"] = RemotePhotoDuplicate(
            nameHash: "nh(other.heic)", contentHash: "ch(\(sha1))", linkState: .active, linkID: "ambiguous")
        checker.linkVisibilityByID["ambiguous"] = .init(
            isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1)

        do {
            let result = try await pipeline.resolve(root)
            XCTFail("Contradictory content evidence must wait: \(result.decision)")
        } catch UploadError.internalFailure(.remoteCopyNotFinal) {}
        XCTAssertNil(store.record(for: root.source)?.remoteLinkID)
    }

    func testUnstatedRoleOfAnInactiveManifestCopyCannotConfirmDeletion() async throws {
        let root = descriptor().withBackupRevision(.init(rawValue: 1))
        let prepared = try await pipeline.resolve(root)
        try await pipeline.recordUploaded(
            root, identity: prepared.identity, remoteVolumeID: "vol", remoteLinkID: "inactive")
        checker.linkVisibilityByID["inactive"] = .init(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1, hasExplicitPhotoState: false)

        do {
            let result = try await pipeline.resolve(root)
            XCTFail("A timestamp without a role must wait: \(result.decision)")
        } catch UploadError.internalFailure(.remoteCopyNotFinal) {}
        XCTAssertEqual(store.record(for: root.source)?.outcome, UploadIdentityManifestStore.Outcome.uploaded.rawValue)
    }

    func testPrimeReadsTheVisibilityOfTheUpcomingRootsInBatches() async throws {
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, batchSize: 2)
        let roots = rootsWithActiveTwins(5).map { $0.withBackupRevision(.init(rawValue: 1)) }
        checker.relatedLinkIDsByMainLinkID["burst-main"] = ["link-4"]

        await pipeline.prime(roots)
        let lookaheadReads = checker.linkVisibilityCallCount
        XCTAssertEqual(lookaheadReads, 3, "lookahead batches five roots in groups of two")
        var decisions: [UploadDuplicateDecision] = []
        for root in roots {
            decisions.append(try await pipeline.resolve(root).decision)
        }

        XCTAssertEqual(
            decisions,
            (0..<4).map { UploadDuplicateDecision.skip(.activeDuplicate, remoteLinkID: "link-\($0)") } + [.upload],
            "a related file is still no backup of a root")
        XCTAssertEqual(
            checker.linkVisibilityCallCount - lookaheadReads, 4,
            "each active duplicate root starting after lookahead needs a current read")
    }

    /// A name row counts as a backup only with a current state (#879). The states that a failed prime read could not
    /// give are read again, in batches like the prime read, not once for each root.
    func testAFailedPrimeReadIsReadAgainInBatchesBeforeTheNameRowsCount() async throws {
        pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, batchSize: 2)
        let roots = rootsWithActiveTwins(3)
        checker.linkVisibilityError = UploadError.backend("metadata endpoint down")

        await pipeline.prime(roots)
        XCTAssertEqual(checker.linkVisibilityCallCount, 2)
        checker.linkVisibilityError = nil
        for (index, root) in roots.enumerated() {
            let result = try await pipeline.resolve(root)
            XCTAssertEqual(result.decision, .skip(.activeDuplicate, remoteLinkID: "link-\(index)"))
        }

        XCTAssertEqual(checker.linkVisibilityCallCount, 4, "3 roots in batches of 2 cost 2 more reads, not 3")
    }

    func testResolveCancellationDuringHashingPropagates() async throws {
        hasher.delay = .seconds(5)
        let d = descriptor()
        let pipeline = self.pipeline!
        let task = Task { _ = try await pipeline.resolve(d) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // expected
        }
    }
}

/// The real manifest, with a merge of exact duplicates that moves rows right before the next write.
private final class RebindBeforeNextWriteStore: UploadIdentityStore, @unchecked Sendable {
    private let base: UploadIdentityManifestStore
    private let lock = NSLock()
    private var pending: (moves: [UploadRemoteLinkMove], epoch: String)?

    init(base: UploadIdentityManifestStore) { self.base = base }

    func rebindBeforeNextWrite(_ moves: [UploadRemoteLinkMove], hashKeyEpoch: String) {
        lock.withLock { pending = (moves, hashKeyEpoch) }
    }

    private func rebindIfPending() {
        let rebind: (moves: [UploadRemoteLinkMove], epoch: String)? = lock.withLock {
            defer { pending = nil }
            return pending
        }
        if let rebind { XCTAssertTrue(base.rebindRemoteLinks(rebind.moves, hashKeyEpoch: rebind.epoch)) }
    }

    func record(for source: UploadSourceIdentity) -> UploadIdentityRecord? { base.record(for: source) }
    func trustedRecords(contentHash: String, hashKeyEpoch: String, limit: Int) -> [UploadIdentityRecord] {
        base.trustedRecords(contentHash: contentHash, hashKeyEpoch: hashKeyEpoch, limit: limit)
    }
    func upsert(_ record: UploadIdentityRecord) -> Bool {
        rebindIfPending()
        return base.upsert(record)
    }
    func upsert(_ record: UploadIdentityRecord, keepingRemoteLinkChangedFrom readLinkID: String?) -> Bool {
        rebindIfPending()
        return base.upsert(record, keepingRemoteLinkChangedFrom: readLinkID)
    }
    func forgetRemoteLinks(_ linkIDs: Set<String>, of source: UploadSourceIdentity, in volumeID: String?) -> Bool {
        base.forgetRemoteLinks(linkIDs, of: source)
    }
    func rebindRemoteLinks(_ moves: [UploadRemoteLinkMove], hashKeyEpoch: String) -> Bool {
        base.rebindRemoteLinks(moves, hashKeyEpoch: hashKeyEpoch)
    }
}

extension UploadDedupePipelineTests {
    func testCrossSourceRestoreAdoptionRejectsContextRemovedDuringNameLookup() async throws {
        try await assertRevokedRestoreAdoption(exactFallback: false, removeRegistration: true)
    }

    func testExactRestoreFallbackRejectsContextRemovedDuringLookup() async throws {
        try await assertRevokedRestoreAdoption(exactFallback: true, removeRegistration: true)
    }

    func testRestoreAdoptionRejectsCapturedAuthorityInvalidatedDuringEitherLookup() async throws {
        for exact in [false, true] {
            try await assertRevokedRestoreAdoption(exactFallback: exact, removeRegistration: false)
        }
    }

    func testRestoreAdoptionKeepsTheCapturedValidityWhenTheSameContextIsRegisteredAgain() async throws {
        for exact in [false, true] {
            try await assertRevokedRestoreAdoption(
                exactFallback: exact, removeRegistration: false, replaceRegistration: true)
        }
    }

    private func assertRevokedRestoreAdoption(
        exactFallback: Bool, removeRegistration: Bool, replaceRegistration: Bool = false
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = try XCTUnwrap(
            UploadIdentityManifestStore(url: directory.appendingPathComponent("identity.sqlite")))
        defer { manifest.close() }
        let checker = FakeChecker()
        let date = Date(timeIntervalSince1970: 1000)
        let pipeline = UploadDedupePipeline(store: manifest, checker: checker, now: { date })
        let digest = Data(repeating: 0xCA, count: 20)
        let hex = UploadContentSHA1.hexString(digest: digest)
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "revoked-restore")
        let descriptor = UploadResourceDescriptor(
            source: source, fileURL: directory.appendingPathComponent("RESTORE.HEIC"),
            filename: "RESTORE.HEIC", fileSize: 20, modificationDate: date,
            precomputedSHA1Digest: digest, backupRevision: .init(rawValue: 7))
        let before = UploadIdentityRecord(
            source: source, filename: descriptor.filename, correctedName: descriptor.filename,
            fileSize: descriptor.fileSize, modificationDate: date, sha1Hex: hex,
            nameHash: "nh(RESTORE.HEIC)", contentHash: "ch(\(hex))", hashKeyEpoch: "epoch-1", updatedAt: date)
        XCTAssertTrue(manifest.upsert(before))
        if exactFallback {
            checker.findError = UploadError.backend("Detailed name lookup unavailable")
            checker.exactActiveDuplicates = [.init(volumeID: "vol", nodeID: "donor")]
        } else {
            var donor = before
            donor.source = .init(kind: .photoLibraryAsset, identifier: "other-source")
            donor.remoteVolumeID = "vol"
            donor.remoteLinkID = "donor"
            donor.outcome = UploadIdentityManifestStore.Outcome.uploaded.rawValue
            XCTAssertTrue(manifest.upsert(donor))
        }
        checker.linkVisibilityByID["donor"] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let current = Restore829Validity()
        let context = UploadRestoredCompoundContext(
            source: source, revision: .init(rawValue: 7), generation: 2,
            confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"))
        try await pipeline.prepareRestoredCompound(context, isCurrent: { current.value })
        let reached = Restore829Validity()
        let revoke: @Sendable () async -> Void = {
            reached.invalidate()
            if removeRegistration { await pipeline.endRestoredCompound(context) } else { current.invalidate() }
            if replaceRegistration {
                do { try await pipeline.prepareRestoredCompound(context, isCurrent: { true }) } catch {
                    XCTFail("Fixture prerequisite: the replacement registration must succeed: \(error)")
                }
            }
        }
        if exactFallback { checker.exactLookupGate = revoke } else { checker.nameLookupGate = revoke }
        var cancelled = false
        do {
            _ = try await pipeline.resolve(descriptor)
        } catch {
            if UploadError.isCancellation(error) { cancelled = true } else { throw error }
        }
        XCTAssertFalse(reached.value, "The suspended lookup must revoke the original restore authority")
        XCTAssertFalse(Task.isCancelled, "The registry change, not task cancellation, must reject the result")
        XCTAssertTrue(cancelled, "A revoked restore cannot adopt a different source's remote photo")
        XCTAssertEqual(manifest.record(for: source), before, "No adoption write may survive revoked authority")
        XCTAssertEqual(checker.exactFindCallCount, exactFallback ? 1 : 0)
        await pipeline.uploadDidFail(descriptor)
    }

    private struct Restore829Checker: UploadDuplicateChecking {
        let inner: FakeChecker
        let omitted: Set<String>
        func ownPhotosVolumeID() async throws -> String { try await inner.ownPhotosVolumeID() }
        func hashKeyEpoch() async throws -> String { try await inner.hashKeyEpoch() }
        func nameHash(forCorrectedName name: String) async throws -> String {
            try await inner.nameHash(forCorrectedName: name)
        }
        func contentHash(forSHA1Hex hex: String) async throws -> String { try await inner.contentHash(forSHA1Hex: hex) }
        func findDuplicates(nameHashes: [String]) async throws -> [RemotePhotoDuplicate] {
            try await inner.findDuplicates(nameHashes: nameHashes)
        }
        func findDuplicate(contentHash: String) async throws -> RemotePhotoDuplicate? {
            try await inner.findDuplicate(contentHash: contentHash)
        }
        func findDuplicates(contentHash: String, limit: Int) async throws -> [RemotePhotoDuplicate] {
            try await inner.findDuplicates(contentHash: contentHash, limit: limit)
        }
        func relatedPhotoLinkIDs(ofMainLinkID link: String) async throws -> Set<String> {
            try await inner.relatedPhotoLinkIDs(ofMainLinkID: link)
        }
        func linkVisibility(of links: [String]) async throws -> [String: RemoteLinkVisibility] {
            try await inner.linkVisibility(of: links).filter { !omitted.contains($0.key) }
        }
    }

    private final class Restore829ReadCount: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        var count: Int { lock.withLock { reads } }
        func next() -> Int {
            lock.withLock {
                reads += 1
                return reads
            }
        }
    }

    private final class Restore829Validity: @unchecked Sendable {
        private let lock = NSLock()
        private var valid = true
        var value: Bool { lock.withLock { valid } }
        func invalidate() { lock.withLock { valid = false } }
    }

    private func restore829PipelineCase(
        confirmed: RemoteLinkVisibility?, destination: RemoteLinkVisibility?, member: RemoteLinkVisibility?,
        underDestination: Bool = false, revisionMismatch: Bool = false,
        invalidateDuringRead: Bool = false, sourceID: String = "restore-source", endDuringRelatedRead: Bool = false,
        asBurstMember: Bool = false, invalidateDuringSecondRead: Bool = false
    ) async throws -> (UploadDuplicateDecision?, Bool, UploadIdentityRecord?) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = try XCTUnwrap(
            UploadIdentityManifestStore(url: directory.appendingPathComponent("identities.sqlite")))
        defer { manifest.close() }
        let checker = FakeChecker()
        let omitted = Set(
            [("confirmed", confirmed), ("destination", destination), ("member", member)].compactMap {
                $0.1 == nil ? $0.0 : nil
            })
        let pipeline = UploadDedupePipeline(
            store: manifest, checker: Restore829Checker(inner: checker, omitted: omitted))
        let digest = Data(repeating: 0xAB, count: 20)
        let hex = UploadContentSHA1.hexString(digest: digest)
        let source = UploadSourceIdentity(
            kind: .photoLibraryAsset, identifier: sourceID,
            resource: asBurstMember || endDuringRelatedRead || invalidateDuringRead
                ? .burstMember(ordinal: 0) : .livePairedVideo)
        let d = UploadResourceDescriptor(
            source: source, fileURL: directory.appendingPathComponent("video"),
            filename: "RESTORE.MOV", fileSize: 20, modificationDate: Date(timeIntervalSince1970: 1000),
            precomputedSHA1Digest: digest, mainRemoteLinkID: "destination",
            backupRevision: .init(rawValue: revisionMismatch ? 8 : 7))
        let name = ProtonPhotoNameCorrection.correctedName(for: d.filename)
        let record = UploadIdentityRecord(
            source: source, filename: d.filename, correctedName: name,
            fileSize: d.fileSize, modificationDate: d.modificationDate, sha1Hex: hex,
            nameHash: "nh(\(name))", contentHash: "ch(\(hex))", hashKeyEpoch: "epoch-1",
            remoteVolumeID: "vol", remoteLinkID: "member",
            outcome: UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue,
            updatedAt: Date(timeIntervalSince1970: 1000))
        XCTAssertTrue(manifest.upsert(record))
        checker.remoteItemsByNameHash[record.nameHash] = [
            .init(
                nameHash: record.nameHash, contentHash: record.contentHash,
                linkState: .trashed, linkID: "member")
        ]
        checker.remoteItemsByContentHash[record.contentHash] = checker.remoteItemsByNameHash[record.nameHash]?.first
        checker.linkVisibilityByID = ["confirmed": confirmed, "destination": destination, "member": member]
            .compactMapValues { $0 }
        checker.relatedLinkIDsByMainLinkID["destination"] = underDestination ? ["member"] : []
        let current = Restore829Validity()
        let context = UploadRestoredCompoundContext(
            source: .init(kind: .photoLibraryAsset, identifier: "restore-source"),
            revision: .init(rawValue: 7), generation: 2, confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"))
        try await pipeline.prepareRestoredCompound(context, isCurrent: { current.value })
        if invalidateDuringRead { checker.onVisibilityLookup = { current.invalidate() } }
        let reads = Restore829ReadCount()
        if invalidateDuringSecondRead {
            checker.onVisibilityLookup = { if reads.next() == 2 { current.invalidate() } }
        }
        if endDuringRelatedRead { checker.relatedLookupGate = { await pipeline.endRestoredCompound(context) } }
        var decision: UploadDuplicateDecision?
        var cancelled = false
        do {
            decision = try await pipeline.resolve(d).decision
        } catch {
            if UploadError.isCancellation(error) { cancelled = true } else { throw error }
        }
        if invalidateDuringRead {
            XCTAssertTrue(
                checker.relatedLookups.isEmpty, "Revoked authority must stop before another related-files request")
        }
        if endDuringRelatedRead {
            XCTAssertFalse(checker.relatedLookups.isEmpty, "The last-read gate must really be reached")
        }
        if invalidateDuringSecondRead {
            XCTAssertGreaterThanOrEqual(reads.count, 2, "The second visibility read must really be reached")
        }
        await pipeline.uploadDidFail(d)
        let after = manifest.record(for: source)
        await pipeline.endRestoredCompound(context)
        return (decision, cancelled, after)
    }

    func testRestoredRetainedMemberRequiresEachFreshPositiveProof() async throws {
        let activeMain = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil)
        let activeMember = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: "confirmed")
        let cases: [(String, RemoteLinkVisibility?, RemoteLinkVisibility?, RemoteLinkVisibility?)] = [
            ("confirmed missing", nil, activeMain, activeMember),
            ("confirmed inactive", .init(isActive: false, mainPhotoLinkID: nil), activeMain, activeMember),
            ("confirmed is related", .init(isActive: true, mainPhotoLinkID: "foreign"), activeMain, activeMember),
            (
                "confirmed inferred", .init(isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false),
                activeMain, activeMember
            ),
            ("destination missing", activeMain, nil, activeMember),
            ("destination inactive", activeMain, .init(isActive: false, mainPhotoLinkID: nil), activeMember),
            ("destination is related", activeMain, .init(isActive: true, mainPhotoLinkID: "foreign"), activeMember),
            (
                "destination inferred", activeMain,
                .init(isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false), activeMember
            ),
            ("member missing", activeMain, activeMain, nil),
            ("member inactive", activeMain, activeMain, .init(isActive: false, mainPhotoLinkID: "confirmed")),
            (
                "member inferred", activeMain, activeMain,
                .init(isActive: true, mainPhotoLinkID: "confirmed", hasExplicitPhotoState: false)
            ),
            ("standalone member", activeMain, activeMain, activeMain),
            ("foreign parent", activeMain, activeMain, .init(isActive: true, mainPhotoLinkID: "foreign")),
        ]
        for (label, confirmed, destination, member) in cases {
            let (decision, cancelled, row) = try await restore829PipelineCase(
                confirmed: confirmed, destination: destination, member: member)
            XCTAssertFalse(cancelled, label)
            XCTAssertFalse(try XCTUnwrap(decision).uploadsBytes, label)
            XCTAssertEqual(row?.remoteLinkID, "member", label)
            XCTAssertEqual(row?.outcome, UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue, label)
        }
    }

    func testRestoredMemberDecisionWritesNoRowUnderAuthorityRevokedDuringTheSecondRead() async throws {
        let main = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let (decision, cancelled, row) = try await restore829PipelineCase(
            confirmed: main, destination: main,
            member: .init(isActive: true, mainPhotoLinkID: "destination", hasExplicitState: true),
            underDestination: true,
            invalidateDuringSecondRead: true)
        XCTAssertNil(decision)
        XCTAssertTrue(cancelled, "Authority revoked during the role read cannot decide the copy")
        XCTAssertEqual(
            row?.outcome, UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue,
            "No duplicateActive row may be saved under revoked authority")
    }

    func testRestoredMemberUnderDestinationIsAnActiveDuplicate() async throws {
        let main = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let (decision, cancelled, row) = try await restore829PipelineCase(
            confirmed: main, destination: main,
            member: .init(isActive: true, mainPhotoLinkID: "destination", hasExplicitState: true),
            underDestination: true)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(decision, .skip(.activeDuplicate, remoteLinkID: "member"))
        XCTAssertEqual(row?.outcome, UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)
    }

    func testRestoredBurstCannotAdoptAMemberWithoutFreshMemberProof() async throws {
        let main = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil)
        let cases: [(String, RemoteLinkVisibility?)] = [
            ("missing", nil),
            ("inactive", .init(isActive: false, mainPhotoLinkID: "destination")),
            ("inferred", .init(isActive: true, mainPhotoLinkID: "destination", hasExplicitPhotoState: false)),
            ("wrong parent", .init(isActive: true, mainPhotoLinkID: "foreign")),
        ]
        for (label, member) in cases {
            let (decision, cancelled, row) = try await restore829PipelineCase(
                confirmed: main, destination: main, member: member, underDestination: true, asBurstMember: true)
            XCTAssertFalse(cancelled, label)
            XCTAssertFalse(try XCTUnwrap(decision).uploadsBytes, label)
            XCTAssertNotEqual(decision, .skip(.activeDuplicate, remoteLinkID: "member"), label)
            XCTAssertEqual(row?.remoteLinkID, "member", label)
            XCTAssertEqual(row?.outcome, UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue, label)
        }
    }

    func testRestoredBurstAdoptsAMemberWithFreshStateAndDestinationMembership() async throws {
        let main = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let (decision, cancelled, row) = try await restore829PipelineCase(
            confirmed: main, destination: main,
            member: .init(isActive: true, mainPhotoLinkID: "destination", hasExplicitState: true),
            underDestination: true, asBurstMember: true)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(decision, .skip(.activeDuplicate, remoteLinkID: "member"))
        XCTAssertEqual(row?.outcome, UploadIdentityManifestStore.Outcome.duplicateActive.rawValue)
    }

    func testRestoredMemberCanCopyOnlyFromTheConfirmedActiveMain() async throws {
        let main = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        let (decision, cancelled, _) = try await restore829PipelineCase(
            confirmed: main, destination: main,
            member: .init(isActive: true, mainPhotoLinkID: "confirmed", hasExplicitState: true))
        XCTAssertFalse(cancelled)
        XCTAssertTrue(
            try XCTUnwrap(decision).uploadsBytes, "A fresh own member may supply exactly the missing secondary")
    }

    func testRestoredMemberRejectsOtherSourceRevisionAndStaleAuthority() async throws {
        let main = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil)
        let member = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: "confirmed")
        let (wrongSource, _, _) = try await restore829PipelineCase(
            confirmed: main, destination: main, member: member, sourceID: "other-source")
        XCTAssertFalse(try XCTUnwrap(wrongSource).uploadsBytes, "Restore authority cannot cross sources")
        let (_, wrongRevisionCancelled, _) = try await restore829PipelineCase(
            confirmed: main, destination: main, member: member, revisionMismatch: true)
        XCTAssertTrue(wrongRevisionCancelled, "The resource must name the exact current queue revision")
        let (_, staleCancelled, row) = try await restore829PipelineCase(
            confirmed: main, destination: main, member: member, invalidateDuringRead: true)
        XCTAssertTrue(staleCancelled, "A generation change during the read revokes the decision")
        XCTAssertEqual(row?.outcome, UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue)
    }
}

extension UploadDedupePipelineTests {
    func testRestoreAuthorityRejectsSecondaryAndAlreadyStaleRegistration() async throws {
        let p = UploadDedupePipeline(store: FakeIdentityStore(), checker: FakeChecker())
        for secondary in [true, false] {
            let context = UploadRestoredCompoundContext(
                source: .init(
                    kind: .photoLibraryAsset, identifier: "registration",
                    resource: secondary ? .livePairedVideo : .primary), revision: .init(rawValue: 7), generation: 1,
                confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"))
            var cancelled = false
            do { try await p.prepareRestoredCompound(context, isCurrent: { secondary }) } catch {
                if UploadError.isCancellation(error) { cancelled = true } else { throw error }
            }
            XCTAssertTrue(
                cancelled,
                secondary
                    ? "A secondary cannot own the compound authority" : "An already stale decision cannot register")
        }
    }

    func testEndingAnOldRestoreContextPreservesTheNewGeneration() async throws {
        let checker = FakeChecker()
        checker.linkVisibilityByID["confirmed"] = .init(isActive: true, mainPhotoLinkID: nil)
        let p = UploadDedupePipeline(store: FakeIdentityStore(), checker: checker)
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "restore-context")
        let old = UploadRestoredCompoundContext(
            source: source, revision: .init(rawValue: 7), generation: 1,
            confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"))
        let new = UploadRestoredCompoundContext(
            source: source, revision: .init(rawValue: 7), generation: 2,
            confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"))
        try await p.prepareRestoredCompound(old, isCurrent: { true })
        try await p.prepareRestoredCompound(new, isCurrent: { true })
        await p.endRestoredCompound(old)
        let result = try await p.restoredPhotoOutcome(new)
        XCTAssertEqual(result, .completed, "The old callback must not retire a newer registered generation")
        await p.endRestoredCompound(new)
        let ended = try await p.restoredPhotoOutcome(new)
        XCTAssertEqual(ended, .unreadable)
    }
}

extension UploadDedupePipelineTests {
    func testRestoredPhotoOutcomeWaitsForAnActiveMemberUnderAnotherMain() async throws {
        for parent in ["confirmed", "another-main"] {
            let checker = FakeChecker()
            checker.linkVisibilityByID["confirmed"] = .init(isActive: true, mainPhotoLinkID: nil)
            checker.linkVisibilityByID["member"] = .init(isActive: true, mainPhotoLinkID: parent)
            let store = FakeIdentityStore()
            let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "member-parent")
            let member = UploadSourceIdentity(
                kind: .photoLibraryAsset, identifier: source.identifier, resource: .burstMember(ordinal: 0))
            XCTAssertTrue(
                store.upsert(
                    UploadIdentityRecord(
                        source: member, filename: "MEMBER.HEIC", correctedName: "MEMBER.HEIC", fileSize: 1,
                        modificationDate: Date(timeIntervalSince1970: 1000), sha1Hex: "aa", nameHash: "nh",
                        contentHash: "ch", hashKeyEpoch: "epoch-1", remoteVolumeID: "vol", remoteLinkID: "member",
                        outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue,
                        updatedAt: Date(timeIntervalSince1970: 1000))))
            let p = UploadDedupePipeline(store: store, checker: checker)
            let context = UploadRestoredCompoundContext(
                source: source, revision: .init(rawValue: 7), generation: 1,
                confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"), requiredMembers: [member.resource])
            try await p.prepareRestoredCompound(context, isCurrent: { true })
            let result = try await p.restoredPhotoOutcome(context)
            if parent == "confirmed" {
                XCTAssertEqual(result, .completed, "Control: the active member sits under the confirmed main")
            } else {
                guard case .waiting = result else {
                    return XCTFail("An active member under another main does not complete the compound")
                }
            }
        }
    }

    func testRestoredPhotoOutcomeRequiresFreshExplicitActiveMainState() async throws {
        for kind in ["missing", "inferred", "inactive", "related", "trashed"] {
            let checker = FakeChecker()
            switch kind {
            case "inferred":
                checker.linkVisibilityByID["confirmed"] = .init(
                    isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false)
            case "inactive": checker.linkVisibilityByID["confirmed"] = .init(isActive: false, mainPhotoLinkID: nil)
            case "related": checker.linkVisibilityByID["confirmed"] = .init(isActive: true, mainPhotoLinkID: "foreign")
            case "trashed":
                checker.linkVisibilityByID["confirmed"] = .init(isActive: false, mainPhotoLinkID: nil, trashTime: 1000)
            default: break
            }
            let p = UploadDedupePipeline(store: FakeIdentityStore(), checker: checker)
            let context = UploadRestoredCompoundContext(
                source: .init(kind: .photoLibraryAsset, identifier: "fresh-main"),
                revision: .init(rawValue: 7), generation: 1,
                confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"))
            try await p.prepareRestoredCompound(context, isCurrent: { true })
            let result = try await p.restoredPhotoOutcome(context)
            XCTAssertEqual(result, kind == "trashed" ? .remoteTrashed : .unreadable, kind)
            XCTAssertEqual(checker.linkVisibilityCallCount, 1, "The outcome must use a fresh remote read")
        }
    }
}

extension UploadDedupePipelineTests {
    func testRestoredDecisionRejectsAContextRemovedDuringTheLastRelatedLookup() async throws {
        let main = RemoteLinkVisibility(isActive: true, mainPhotoLinkID: nil)
        let (_, cancelled, row) = try await restore829PipelineCase(
            confirmed: main, destination: main,
            member: .init(isActive: true, mainPhotoLinkID: "confirmed"), endDuringRelatedRead: true)
        XCTAssertTrue(cancelled, "A context removed after the first proof cannot publish a later upload decision")
        XCTAssertEqual(row?.outcome, UploadIdentityManifestStore.Outcome.duplicateTrashed.rawValue)
    }

    func testRestoredPhotoOutcomeRechecksCurrentnessAfterTheVisibilityAwait() async throws {
        let checker = FakeChecker()
        let valid = Restore829Validity()
        checker.linkVisibilityByID["confirmed"] = .init(isActive: true, mainPhotoLinkID: nil)
        checker.onVisibilityLookup = { valid.invalidate() }
        let p = UploadDedupePipeline(store: FakeIdentityStore(), checker: checker)
        let context = UploadRestoredCompoundContext(
            source: .init(kind: .photoLibraryAsset, identifier: "fresh-main"),
            revision: .init(rawValue: 7), generation: 1, confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"))
        try await p.prepareRestoredCompound(context, isCurrent: { valid.value })
        let result = try await p.restoredPhotoOutcome(context)
        XCTAssertEqual(result, .unreadable, "A generation changed during the fresh read")
        XCTAssertEqual(checker.linkVisibilityCallCount, 1)
    }
}

/// Holds a task so that a fake can cancel it while the task waits in the fake.
final class CancellableTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<UploadPreflightResult, Error>?
    private var cancelRequested = false

    func set(_ task: Task<UploadPreflightResult, Error>) {
        let cancelNow = lock.withLock {
            self.task = task
            return cancelRequested
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock {
            cancelRequested = true
            return self.task
        }
        task?.cancel()
    }
}
