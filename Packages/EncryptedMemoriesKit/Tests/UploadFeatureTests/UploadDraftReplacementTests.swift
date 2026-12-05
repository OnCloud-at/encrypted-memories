import CryptoKit
import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// A ledger store in memory that can fail its reads and writes like an unavailable Keychain.
final class MemoryClientUIDLedgerStorage: UploadClientUIDLedgerStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var readFailure: (any Error)?
    private var writeFailure: (any Error)?
    private var writeCount = 0

    init(stored: Data? = nil) { self.stored = stored }

    var data: Data? { lock.withLock { stored } }
    var writes: Int { lock.withLock { writeCount } }
    func failReads(_ error: (any Error)?) { lock.withLock { readFailure = error } }
    func failWrites(_ error: (any Error)?) { lock.withLock { writeFailure = error } }

    func loadLedger() throws -> Data? {
        try lock.withLock {
            if let readFailure { throw readFailure }
            return stored
        }
    }

    func saveLedger(_ data: Data) throws {
        try lock.withLock {
            if let writeFailure { throw writeFailure }
            writeCount += 1
            stored = data
        }
    }
}

/// A test upload client identity in the production shape: a platform prefix and a SHA-256 hex digest.
func testClientUID(_ seed: String, prefix: String = "macOS_") -> String {
    prefix + SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
}

final class UploadClientUIDLedgerTests: XCTestCase {
    private struct Unreadable: Error {}

    func testRecordAppendsTheIdentityOnceAndKeepsTheOrder() throws {
        let storage = MemoryClientUIDLedgerStorage()
        let ledger = UploadClientUIDLedger(storage: storage)
        let first = testClientUID("first")
        let second = testClientUID("second", prefix: "iOS_")

        XCTAssertTrue(ledger.record(first))
        XCTAssertTrue(ledger.record(second))
        XCTAssertTrue(ledger.record(first), "an identity that the ledger holds is still recorded")

        XCTAssertEqual(ledger.recordedClientUIDs(), [first, second])
        XCTAssertEqual(UploadClientUIDLedger.decode(try XCTUnwrap(storage.data)), [first, second])
        XCTAssertEqual(storage.writes, 2, "recording a known identity again writes nothing")
    }

    func testTheLedgerKeepsTheNewestBoundEntriesAndDropsTheOldest() {
        let storage = MemoryClientUIDLedgerStorage()
        let ledger = UploadClientUIDLedger(storage: storage)
        let identities = (0...UploadClientUIDLedger.bound).map { testClientUID("sign-in-\($0)") }

        for identity in identities { XCTAssertTrue(ledger.record(identity)) }

        let recorded = ledger.recordedClientUIDs()
        XCTAssertEqual(UploadClientUIDLedger.bound, 32)
        XCTAssertEqual(recorded.count, UploadClientUIDLedger.bound)
        XCTAssertFalse(recorded.contains(identities[0]), "the oldest identity leaves the ledger")
        XCTAssertTrue(recorded.contains(identities[1]))
        XCTAssertTrue(recorded.contains(identities[UploadClientUIDLedger.bound]))
    }

    func testAFailedReadCountsAsAnEmptyLedgerAndIsNeverOverwritten() {
        let earlier = testClientUID("earlier")
        let storage = MemoryClientUIDLedgerStorage(stored: UploadClientUIDLedger.encode([earlier]))
        let ledger = UploadClientUIDLedger(storage: storage)
        let readFailures = PhotoDiagnostics.shared.counter("upload.clientLedger.readFailed")
        storage.failReads(Unreadable())

        XCTAssertEqual(ledger.recordedClientUIDs(), [], "an unreadable ledger proves no draft (fail closed)")
        XCTAssertFalse(ledger.record(testClientUID("current")))
        XCTAssertEqual(storage.writes, 0, "a ledger that cannot be read now is never replaced")
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.clientLedger.readFailed"), readFailures + 2)
        XCTAssertEqual(
            PhotoDiagnostics.shared.supportSnapshot().counters["upload.clientLedger.readFailed"], readFailures + 2,
            "the support export carries the count")

        storage.failReads(nil)
        XCTAssertEqual(ledger.recordedClientUIDs(), [earlier], "the earlier entries survive the failed read")
    }

    func testAFailedWriteLeavesTheIdentityOutside() {
        let storage = MemoryClientUIDLedgerStorage()
        let ledger = UploadClientUIDLedger(storage: storage)
        storage.failWrites(Unreadable())

        XCTAssertFalse(ledger.record(testClientUID("current")))
        XCTAssertEqual(ledger.recordedClientUIDs(), [])
    }

    func testADamagedLedgerCountsAsEmptyAndRestartsWithTheCurrentIdentity() {
        let storage = MemoryClientUIDLedgerStorage(stored: Data("not a ledger".utf8))
        let ledger = UploadClientUIDLedger(storage: storage)
        let current = testClientUID("current")

        XCTAssertEqual(ledger.recordedClientUIDs(), [])
        XCTAssertTrue(ledger.record(current))
        XCTAssertEqual(ledger.recordedClientUIDs(), [current])
    }

    func testTheLedgerHoldsOnlyHashedIdentities() {
        let storage = MemoryClientUIDLedgerStorage()
        let ledger = UploadClientUIDLedger(storage: storage)

        XCTAssertFalse(ledger.record("session-uid-in-plain-text"))
        XCTAssertFalse(ledger.record("macOS_" + String(repeating: "A", count: 64)), "uppercase is no digest")
        XCTAssertFalse(ledger.record("web_" + String(repeating: "a", count: 64)), "another client is never recorded")
        XCTAssertNil(storage.data)
        XCTAssertNil(UploadClientUIDLedger.decode(UploadClientUIDLedger.encode(["plain-session-uid"])))
    }

    func testTwoAccountsKeepSeparateLedgers() {
        let first = UploadClientUIDLedger(storage: MemoryClientUIDLedgerStorage())
        let second = UploadClientUIDLedger(storage: MemoryClientUIDLedgerStorage())
        let identity = testClientUID("account-a")

        XCTAssertTrue(first.record(identity))

        XCTAssertEqual(first.recordedClientUIDs(), [identity])
        XCTAssertEqual(second.recordedClientUIDs(), [], "the ledger of one account proves nothing for another")
    }

    func testTheDiagnosticLabelNamesOnlyThePlatformPrefix() {
        XCTAssertEqual(UploadClientUIDPrefix.label(of: testClientUID("a")), "macOS_")
        XCTAssertEqual(UploadClientUIDPrefix.label(of: testClientUID("a", prefix: "iOS_")), "iOS_")
        XCTAssertEqual(UploadClientUIDPrefix.label(of: testClientUID("a", prefix: "apple_")), "apple_")
        XCTAssertEqual(UploadClientUIDPrefix.label(of: "web-client-1"), "other")
        XCTAssertEqual(UploadClientUIDPrefix.label(of: nil), "none")
        XCTAssertEqual(UploadClientUIDPrefix.label(of: ""), "none")
    }
}

final class UploadDraftReplacementRuleTests: XCTestCase {
    private typealias Facts = UploadDraftReplacementRule.Facts

    private let allHold = Facts(
        rowIsDraftOrOmitted: true, stateReadIsFresh: true, stateIsExplicitDraft: true, answeredInPhotosShare: true,
        clientUIDInLedger: true, clientUIDIsCurrent: false, nameHashMatches: true, contentHashMatches: true,
        otherSameNameRowsAreFinal: true, holdsNameClaim: true, admittedNow: true, localFileReadable: true)

    /// Every condition that must hold, with the facts where only that condition is missing.
    private var oneMissing: [(String, Facts, UploadDraftReplacementRule.Verdict)] {
        func with(_ change: (inout Facts) -> Void) -> Facts {
            var facts = allHold
            change(&facts)
            return facts
        }
        return [
            ("row draft or omitted", with { $0.rowIsDraftOrOmitted = false }, .keptMissingCondition),
            ("fresh read", with { $0.stateReadIsFresh = false }, .keptMissingCondition),
            ("explicit State 0", with { $0.stateIsExplicitDraft = false }, .keptMissingCondition),
            ("photos share", with { $0.answeredInPhotosShare = false }, .keptMissingCondition),
            ("in ledger", with { $0.clientUIDInLedger = false }, .keptForeign),
            ("not current", with { $0.clientUIDIsCurrent = true }, .keptMissingCondition),
            ("name hash", with { $0.nameHashMatches = false }, .keptMissingCondition),
            ("content hash", with { $0.contentHashMatches = false }, .keptMissingCondition),
            ("other rows final", with { $0.otherSameNameRowsAreFinal = false }, .keptMissingCondition),
            ("name claim", with { $0.holdsNameClaim = false }, .keptMissingCondition),
            ("admitted", with { $0.admittedNow = false }, .keptMissingCondition),
            ("readable file", with { $0.localFileReadable = false }, .keptMissingCondition),
        ]
    }

    func testEveryConditionHoldingReplacesTheDraft() {
        XCTAssertEqual(UploadDraftReplacementRule.verdict(allHold), .replaced)
    }

    func testEachMissingConditionKeepsTheDraft() {
        XCTAssertEqual(oneMissing.count, 12, "one row for every condition")
        for (condition, facts, expected) in oneMissing {
            XCTAssertEqual(UploadDraftReplacementRule.verdict(facts), expected, condition)
        }
    }

    func testADraftOutsideTheLedgerStaysForeignWhateverElseHolds() {
        var facts = allHold
        facts.clientUIDInLedger = false
        facts.clientUIDIsCurrent = true
        XCTAssertEqual(UploadDraftReplacementRule.verdict(facts), .keptForeign)
    }

    func testEveryDecisionWritesOneCountedLineWithBooleansAndThePrefixOnly() {
        let replaced = PhotoDiagnostics.shared.counter("upload.draftReplacement.replaced")
        let foreign = PhotoDiagnostics.shared.counter("upload.draftReplacement.keptForeign")
        let missing = PhotoDiagnostics.shared.counter("upload.draftReplacement.keptMissingCondition")
        var notInLedger = allHold
        notInLedger.clientUIDInLedger = false

        XCTAssertEqual(UploadDraftReplacementRule.decide(allHold, clientUID: testClientUID("a")), .replaced)
        XCTAssertEqual(UploadDraftReplacementRule.decide(notInLedger, clientUID: "other-client"), .keptForeign)
        XCTAssertEqual(UploadDraftReplacementRule.decide(oneMissing[0].1, clientUID: nil), .keptMissingCondition)

        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.draftReplacement.replaced"), replaced + 1)
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.draftReplacement.keptForeign"), foreign + 1)
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.draftReplacement.keptMissingCondition"), missing + 1)
        let exported = PhotoDiagnostics.shared.supportSnapshot().counters
        XCTAssertEqual(exported["upload.draftReplacement.replaced"], replaced + 1, "the support export carries it")
        XCTAssertEqual(exported["upload.draftReplacement.keptForeign"], foreign + 1)
        XCTAssertEqual(exported["upload.draftReplacement.keptMissingCondition"], missing + 1)
        XCTAssertTrue(allHold.fields.values.allSatisfy { $0 == "0" || $0 == "1" }, "the facts are booleans only")
        XCTAssertEqual(allHold.fields.count, 12)
    }
}

/// The rule through the real duplicate check: the duplicates rows, one state read through the photos share, the
/// ledger, the name claim and the local file, like a backup pass sees them (#1631).
final class UploadDraftReplacementPipelineTests: XCTestCase {
    private var store: FakeIdentityStore!
    private var hasher: FakeHasher!
    private var checker: FakeChecker!
    private var ledgerStorage: MemoryClientUIDLedgerStorage!
    private var directory: URL!
    private let current = testClientUID("this-sign-in")
    private let earlier = testClientUID("earlier-sign-in")
    private let foreign = testClientUID("other-device")
    private let draftLink = "earlier-draft"

    override func setUpWithError() throws {
        try super.setUpWithError()
        store = FakeIdentityStore()
        hasher = FakeHasher()
        checker = FakeChecker()
        ledgerStorage = MemoryClientUIDLedgerStorage()
        let ledger = UploadClientUIDLedger(storage: ledgerStorage)
        XCTAssertTrue(ledger.record(earlier))
        XCTAssertTrue(ledger.record(current))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-replacement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func localFile(
        name: String = "IMG_7.HEIC", resource: UploadSourceIdentity.Resource = .primary,
        mainRemoteLinkID: String? = nil, requiresRelatedMatch: Bool = false
    ) throws -> UploadResourceDescriptor {
        let url = directory.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: url)
        return UploadResourceDescriptor(
            source: .file(url, resource: resource), fileURL: url, filename: name, fileSize: 3,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000), mainRemoteLinkID: mainRemoteLinkID,
            requiresRelatedMatch: requiresRelatedMatch)
    }

    private func pairedVideo() throws -> UploadResourceDescriptor {
        try localFile(name: "IMG_7.MOV", resource: .livePairedVideo, mainRemoteLinkID: "main-photo")
    }

    private func pipeline(now: @escaping @Sendable () -> Date = { Date() }) -> UploadDedupePipeline {
        UploadDedupePipeline(
            store: store, hasher: hasher, checker: checker, currentClientUID: current,
            clientLedger: UploadClientUIDLedger(storage: ledgerStorage), now: now)
    }

    /// The hashes of the local file, read once by a check without any remote row.
    private func identity(of descriptor: UploadResourceDescriptor) async throws -> UploadIdentity {
        let probe = UploadDedupePipeline(store: store, hasher: hasher, checker: checker)
        let result = try await probe.resolve(descriptor)
        await probe.uploadDidFail(descriptor)
        return result.identity
    }

    private func draftRow(
        _ identity: UploadIdentity, linkState: RemotePhotoDuplicate.LinkState? = .draft, clientUID: String? = nil,
        contentHash: String? = nil, linkID: String? = nil
    ) -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: identity.nameHash, contentHash: contentHash ?? identity.contentHash, linkState: linkState,
            linkID: linkID ?? draftLink, clientUID: clientUID ?? earlier)
    }

    private var explicitDraftState: RemoteLinkVisibility {
        RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true,
            isExplicitDraft: true)
    }

    /// Serves the draft like the server: in the name rows, in the content lookup, and in the state read.
    private func serve(_ rows: [RemotePhotoDuplicate], for identity: UploadIdentity, state: RemoteLinkVisibility?) {
        checker.remoteItemsByNameHash[identity.nameHash] = rows
        if let draft = rows.first(where: { $0.linkID == draftLink }) {
            checker.remoteItemsByContentHash[identity.contentHash] = draft
        }
        // `.some(nil)` makes the read answer without the link; a plain nil would fall back to the rows.
        checker.linkVisibilityByID[draftLink] = .some(state)
    }

    /// Asserts that the check waits for a copy that a completed read shows as not final (#1627), without a decision.
    private func assertWaitsForTheCopy(
        _ pipeline: UploadDedupePipeline, _ d: UploadResourceDescriptor, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertCheckFails(pipeline, d, file: file, line: line)
    }

    func testADraftOfAnEarlierSignInWithEqualBytesIsReplaced() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        let reads = checker.linkVisibilityCallCount
        let pipeline = pipeline()

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
        XCTAssertEqual(checker.linkVisibilityCallCount, reads + 1, "one fresh state read proves the draft")
        XCTAssertNil(store.record(for: d.source)?.outcome, "a replacement records no backup before the upload")
        await pipeline.uploadDidFail(d)
    }

    func testARowWithoutLinkStateThatTheReadProvesADraftOfAnEarlierSignInIsReplaced() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity, linkState: nil)], for: identity, state: explicitDraftState)
        let pipeline = pipeline()

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
        await pipeline.uploadDidFail(d)
    }

    /// Only a row that the duplicates answer lists as a draft or without LinkState counts. A listed active copy whose
    /// read shows a draft becomes unknown in the check and keeps waiting.
    func testAListedActiveCopyThatTheReadShowsAsADraftIsNotReplaced() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity, linkState: .active)], for: identity, state: explicitDraftState)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.inconsistentRemoteState, remoteLinkID: draftLink))
    }

    func testADraftOutsideTheLedgerStaysForeignWithoutAStateRead() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity, clientUID: foreign)], for: identity, state: explicitDraftState)
        // The draft-blocked content check of a check without the rule reads its candidates; the rule adds no read.
        var reads = checker.linkVisibilityCallCount
        let withoutRule = try await UploadDedupePipeline(
            store: store, hasher: hasher, checker: checker, currentClientUID: current
        ).resolve(d)
        let readsWithoutRule = checker.linkVisibilityCallCount - reads
        reads = checker.linkVisibilityCallCount
        let foreignLines = PhotoDiagnostics.shared.counter("upload.draftReplacement.keptForeign")

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(withoutRule.decision, .skip(.draftExists, remoteLinkID: draftLink))
        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
        XCTAssertEqual(checker.linkVisibilityCallCount - reads, readsWithoutRule, "a foreign draft costs no state read")
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.draftReplacement.keptForeign"), foreignLines + 1)
    }

    func testARowWithoutLinkStateOutsideTheLedgerKeepsWaiting() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity, linkState: nil, clientUID: foreign)], for: identity, state: explicitDraftState)
        let foreignLines = PhotoDiagnostics.shared.counter("upload.draftReplacement.keptForeign")

        await assertWaitsForTheCopy(pipeline(), d)

        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.draftReplacement.keptForeign"), foreignLines + 1)
    }

    func testADraftWithoutAClientUIDStaysForeign() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        let row = RemotePhotoDuplicate(
            nameHash: identity.nameHash, contentHash: identity.contentHash, linkState: .draft, linkID: draftLink)
        serve([row], for: identity, state: explicitDraftState)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    /// The current sign-in's draft replaces through the existing path, without a state read (unchanged).
    func testTheCurrentSignInsDraftStillReplacesThroughTheExistingPath() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity, clientUID: current)], for: identity, state: nil)
        let reads = checker.linkVisibilityCallCount
        let pipeline = pipeline()

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
        XCTAssertEqual(checker.linkVisibilityCallCount, reads)
        await pipeline.uploadDidFail(d)
    }

    /// A row without LinkState of the current sign-in is outside the rule, which covers earlier sign-ins only:
    /// it keeps waiting as before.
    func testARowWithoutLinkStateOfTheCurrentSignInKeepsWaiting() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity, linkState: nil, clientUID: current)], for: identity, state: explicitDraftState)

        await assertWaitsForTheCopy(pipeline(), d)
    }

    /// Two rows without LinkState with this name and these bytes: the check cannot prove that the draft it would
    /// replace is the only unfinished upload of the name, so both keep waiting, also when one is an own draft.
    func testTwoRowsWithoutLinkStateKeepWaitingAlthoughOneIsAnEarlierDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve(
            [
                draftRow(identity, linkState: nil),
                draftRow(identity, linkState: nil, clientUID: foreign, linkID: "other-unfinished"),
            ], for: identity, state: explicitDraftState)
        checker.linkVisibilityByID["other-unfinished"] = .some(explicitDraftState)
        let missing = PhotoDiagnostics.shared.counter("upload.draftReplacement.keptMissingCondition")

        await assertWaitsForTheCopy(pipeline(), d)

        XCTAssertEqual(
            PhotoDiagnostics.shared.counter("upload.draftReplacement.keptMissingCondition"), missing + 1,
            "the own draft is kept for the second unfinished row")
    }

    /// A row without LinkState whose read is not an explicit draft is outside the rule and keeps waiting.
    func testARowWithoutLinkStateWhoseReadIsNoExplicitDraftKeepsWaitingWithoutADecision() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        let notADraft = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        serve([draftRow(identity, linkState: nil)], for: identity, state: notADraft)
        let lines = ["replaced", "keptForeign", "keptMissingCondition"].map {
            PhotoDiagnostics.shared.counter("upload.draftReplacement.\($0)")
        }

        await assertWaitsForTheCopy(pipeline(), d)

        XCTAssertEqual(
            ["replaced", "keptForeign", "keptMissingCondition"].map {
                PhotoDiagnostics.shared.counter("upload.draftReplacement.\($0)")
            }, lines, "no draft decision for a copy that is not a draft")
    }

    func testADraftWhoseBytesDifferIsKept() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity, contentHash: "ch(other-bytes)")], for: identity, state: explicitDraftState)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testADraftWithoutAContentHashIsKept() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        let row = RemotePhotoDuplicate(
            nameHash: identity.nameHash, contentHash: nil, linkState: .draft, linkID: draftLink, clientUID: earlier)
        serve([row], for: identity, state: explicitDraftState)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testAReadWithoutAnExplicitStateKeepsTheDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        let implicit = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: false, hasExplicitPhotoState: false,
            isExplicitDraft: true)
        serve([draftRow(identity)], for: identity, state: implicit)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testAReadThatGivesAnotherStateKeepsTheDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        let notADraft = RemoteLinkVisibility(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true)
        serve([draftRow(identity)], for: identity, state: notADraft)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testADraftThatThePhotosShareReadDoesNotAnswerIsKept() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: nil)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testAFailedStateReadKeepsTheDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        checker.linkVisibilityError = UploadError.internalFailure(.linkVisibilityIncomplete)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    /// The rule's own read that fails for the network ends the check with that error, so the normal retry follows
    /// and nothing is replaced, like every other read of the check (#877, #1627).
    func testAStateReadThatFailsForTheNetworkRetriesWithoutAReplacement() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        checker.linkVisibilityError = URLError(.notConnectedToInternet)

        do {
            let result = try await pipeline().resolve(d)
            XCTFail("a network failure must not decide the draft, got \(result.decision)")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
    }

    func testACancelledStateReadPropagates() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        checker.linkVisibilityError = URLError(.cancelled)

        do {
            _ = try await pipeline().resolve(d)
            XCTFail("a cancelled read must not decide the draft")
        } catch {
            XCTAssertTrue(UploadError.isCancellation(error), "got \(error)")
        }
    }

    func testAnUnreadableLocalFileKeepsTheDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        try FileManager.default.removeItem(at: d.fileURL)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testASecondDraftOfTheSameNameKeepsBothDrafts() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve(
            [draftRow(identity), draftRow(identity, clientUID: foreign, linkID: "second-draft")], for: identity,
            state: explicitDraftState)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testAFailedLedgerReadKeepsTheDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        ledgerStorage.failReads(URLError(.unknown))

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testAStateReadOlderThanThePrimedLifetimeKeepsTheDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        // Every look at the clock is later than the one before, so the answer is older than its lifetime.
        let clock = SteppingClock(step: UploadDedupePipeline.primedStateLifetime + 1)

        let result = try await pipeline(now: { clock.next() }).resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    /// A row without LinkState of this name and these bytes that the check's own read proves to be a final copy
    /// elsewhere (here a related file of another photo) is no unfinished upload, so it does not keep the own draft.
    func testARowThatTheCheckProvesFinalElsewhereDoesNotKeepTheDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        let elsewhere = draftRow(identity, linkState: nil, clientUID: foreign, linkID: "copy-elsewhere")
        serve([draftRow(identity), elsewhere], for: identity, state: explicitDraftState)
        checker.linkVisibilityByID["copy-elsewhere"] = .some(
            RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: "another-photo", hasExplicitState: true, hasExplicitPhotoState: true))
        let pipeline = pipeline()

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
        await pipeline.uploadDidFail(d)
    }

    /// A failed read of another row of this name and these bytes proves nothing, so the own earlier draft is not
    /// replaced: the photo waits for the copy (#1673).
    func testAFailedReadOfAnotherRowKeepsTheEarlierDraftWaiting() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        let other = draftRow(identity, linkState: nil, clientUID: foreign, linkID: "unreadable-copy")
        serve([draftRow(identity, linkState: nil), other], for: identity, state: explicitDraftState)
        let pipeline = pipeline()
        let checker = try XCTUnwrap(checker)
        let reads = checker.linkVisibilityCallCount
        // The read of the own draft answers; the read of the other row fails.
        checker.onVisibilityLookup = {
            if checker.linkVisibilityCallCount > reads {
                checker.linkVisibilityError = UploadError.internalFailure(.linkVisibilityIncomplete)
            }
        }
        let replaced = PhotoDiagnostics.shared.counter("upload.draftReplacement.replaced")

        await assertWaitsForTheCopy(pipeline, d)

        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.draftReplacement.replaced"), replaced)
    }

    /// The same shape with a row whose read states no role stays unfinished and keeps the own draft.
    func testARowThatTheCheckCannotProveFinalStillKeepsTheDraft() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        let unproven = draftRow(identity, linkState: nil, clientUID: foreign, linkID: "copy-unproven")
        serve([draftRow(identity), unproven], for: identity, state: explicitDraftState)
        checker.linkVisibilityByID["copy-unproven"] = .some(
            RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: nil, hasExplicitState: false, hasExplicitPhotoState: false))

        await assertWaitsForTheCopy(pipeline(), d)
    }

    // MARK: Resources that are not a main photo of their own

    func testAPairedVideoDraftOfAnEarlierSignInIsReplaced() async throws {
        let d = try pairedVideo()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        let pipeline = pipeline()

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
        await pipeline.uploadDidFail(d)
    }

    func testAPairedVideoRowWithoutLinkStateThatTheReadProvesAnEarlierDraftIsReplaced() async throws {
        let d = try pairedVideo()
        let identity = try await identity(of: d)
        serve([draftRow(identity, linkState: nil)], for: identity, state: explicitDraftState)
        let pipeline = pipeline()

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
        await pipeline.uploadDidFail(d)
    }

    func testAPairedVideoDraftOutsideTheLedgerWaits() async throws {
        let d = try pairedVideo()
        let identity = try await identity(of: d)
        serve([draftRow(identity, clientUID: foreign)], for: identity, state: explicitDraftState)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    func testAPairedVideoRowWithoutLinkStateOutsideTheLedgerWaitsForTheCopy() async throws {
        let d = try pairedVideo()
        let identity = try await identity(of: d)
        serve([draftRow(identity, linkState: nil, clientUID: foreign)], for: identity, state: explicitDraftState)

        await assertWaitsForTheCopy(pipeline(), d)
    }

    /// The rule's own read of a paired video that fails for the network ends the check with that error. A paired video
    /// has no draft-blocked content check that would read again, so without the rethrow the draft would park.
    func testAPairedVideoStateReadThatFailsForTheNetworkEndsTheCheck() async throws {
        let d = try pairedVideo()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        checker.linkVisibilityError = URLError(.notConnectedToInternet)

        do {
            let result = try await pipeline().resolve(d)
            XCTFail("a network failure must not decide the draft, got \(result.decision)")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
    }

    func testABurstMemberDraftOfAnEarlierSignInIsReplaced() async throws {
        let d = try localFile(name: "IMG_7_2.HEIC", resource: .burstMember(ordinal: 1), mainRemoteLinkID: "main-photo")
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        let pipeline = pipeline()

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .uploadReplacingDraft)
        await pipeline.uploadDidFail(d)
    }

    func testABurstMemberDraftWithOtherBytesWaits() async throws {
        let d = try localFile(name: "IMG_7_2.HEIC", resource: .burstMember(ordinal: 1), mainRemoteLinkID: "main-photo")
        let identity = try await identity(of: d)
        serve([draftRow(identity, contentHash: "ch(other-bytes)")], for: identity, state: explicitDraftState)

        let result = try await pipeline().resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }

    /// A row without LinkState next to the own earlier draft of a replacing edit's secondary is read, also when the
    /// related list of the main photo leaves it out (#1657). An unfinished row keeps the video waiting, and the draft
    /// is not replaced while it is unfinished.
    func testAnUnfinishedRowNextToTheDraftOfAReplacingEditsSecondaryKeepsItWaiting() async throws {
        let d = try localFile(
            name: "IMG_7.MOV", resource: .livePairedVideo, mainRemoteLinkID: "main-photo", requiresRelatedMatch: true)
        let identity = try await identity(of: d)
        let unfinished = draftRow(identity, linkState: nil, clientUID: foreign, linkID: "other-unfinished")
        serve([draftRow(identity), unfinished], for: identity, state: explicitDraftState)
        let replaced = PhotoDiagnostics.shared.counter("upload.draftReplacement.replaced")

        await assertWaitsForTheCopy(pipeline(), d)

        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.draftReplacement.replaced"), replaced)
    }

    /// The check of an edit whose photo is proven live drops a row without LinkState of an earlier version that this
    /// upload replaces. The SDK replaces by name, so that row of the full duplicates answer still keeps the own earlier
    /// draft (#1631, #1657).
    func testAnEarlierVersionThatTheLiveEditDropsStillKeepsTheDraft() async throws {
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "asset-7")
        func version(_ file: String, at second: TimeInterval) throws -> UploadResourceDescriptor {
            let url = directory.appendingPathComponent(file)
            try Data(file.utf8).write(to: url)
            return UploadResourceDescriptor(
                source: source, fileURL: url, filename: "IMG_7.HEIC", fileSize: Int64(file.utf8.count),
                modificationDate: Date(timeIntervalSince1970: second))
        }
        let original = try version("original.HEIC", at: 1_700_000_000)
        let edit = try version("edited-version.HEIC", at: 1_700_000_100)
        let plain = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, replacementJournal: journal)
        let first = try await plain.resolve(original)
        try await plain.recordUploaded(original, identity: first.identity, remoteVolumeID: "vol", remoteLinkID: "old")
        let contentHash = "ch(\(UploadContentSHA1.hexString(digest: FakeHasher.digest(ofSeed: edit.fileURL.path))))"
        let editIdentity = UploadIdentity(
            correctedName: "IMG_7.HEIC", nameHash: first.identity.nameHash, sha1Hex: "", sha1Digest: Data(),
            contentHash: contentHash)
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "earlier-same-bytes"), for: source)
        checker.linkVisibilityByID["old"] = .some(
            RemoteLinkVisibility(
                isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, hasExplicitPhotoState: true))
        serve(
            [
                draftRow(editIdentity),
                draftRow(editIdentity, linkState: nil, clientUID: foreign, linkID: "earlier-same-bytes"),
            ], for: editIdentity, state: explicitDraftState)
        let missing = PhotoDiagnostics.shared.counter("upload.draftReplacement.keptMissingCondition")
        let pipeline = UploadDedupePipeline(
            store: store, hasher: hasher, checker: checker, currentClientUID: current,
            clientLedger: UploadClientUIDLedger(storage: ledgerStorage), replacementJournal: journal)

        let result = try await pipeline.resolve(edit)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
        XCTAssertEqual(PhotoDiagnostics.shared.counter("upload.draftReplacement.keptMissingCondition"), missing + 1)
    }

    func testWithoutALedgerEveryEarlierDraftStaysForeign() async throws {
        let d = try localFile()
        let identity = try await identity(of: d)
        serve([draftRow(identity)], for: identity, state: explicitDraftState)
        let pipeline = UploadDedupePipeline(store: store, hasher: hasher, checker: checker, currentClientUID: current)

        let result = try await pipeline.resolve(d)

        XCTAssertEqual(result.decision, .skip(.draftExists, remoteLinkID: draftLink))
    }
}

/// A clock that moves forward by `step` at every reading.
private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    private let step: TimeInterval

    init(step: TimeInterval) { self.step = step }

    func next() -> Date {
        lock.withLock {
            current = current.addingTimeInterval(step)
            return current
        }
    }
}
