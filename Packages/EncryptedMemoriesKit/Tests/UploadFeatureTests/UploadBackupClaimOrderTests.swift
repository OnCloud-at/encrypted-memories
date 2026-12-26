import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import UploadCore

/// A claim takes the due rows of the three runnable states in one order, whatever the sizes of the states are.
final class UploadBackupClaimOrderTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-backup-claim-order-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private let now = Date(timeIntervalSince1970: 5_000)

    private func makeStore() throws -> UploadBackupSyncQueueManifestStore {
        try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: tempDir.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)))
    }

    private func source(_ id: String) -> UploadSourceIdentity {
        UploadSourceIdentity(kind: .photoLibraryAsset, identifier: id, resource: .primary)
    }

    /// Rows of the given states with distinct revisions and a share of them not yet due. A fixed generator keeps
    /// the data the same on every run.
    private func rows(_ counts: [(UploadBackupSyncQueueState, Int)]) -> [UploadBackupSyncQueueEntry] {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return seed >> 33
        }
        var revisions = Set<Int64>()
        var result: [UploadBackupSyncQueueEntry] = []
        for (state, count) in counts {
            for index in 0..<count {
                var revision = Int64(next() % 1_000_000) + 1
                while !revisions.insert(revision).inserted { revision += 1 }
                let isDue = next() % 4 != 0
                result.append(
                    UploadBackupSyncQueueEntry(
                        source: source("\(state.rawValue)-\(index)"),
                        revision: UploadBackupRevision(rawValue: revision),
                        originalFilename: "\(state.rawValue)-\(index).heic", state: state,
                        updatedAt: Date(timeIntervalSince1970: isDue ? Double(next() % 4_000) : 9_000)))
            }
        }
        // The newest photo exists three times, twice in one state and once in another, with different updates: the
        // older update goes first, whatever the order of the states is.
        let newest: [(String, UploadBackupSyncQueueState, TimeInterval)] = [
            ("newest-a", .discovered, 10), ("newest-b", .needsRemoteReconciliation, 5), ("newest-c", .discovered, 7),
        ]
        for (id, state, update) in newest {
            result.append(
                UploadBackupSyncQueueEntry(
                    source: source(id), revision: UploadBackupRevision(rawValue: 5_000_000),
                    originalFilename: "\(id).heic", state: state, updatedAt: Date(timeIntervalSince1970: update)))
        }
        return result
    }

    /// Claims in rounds and checks each round against the order that the rule states: newest revision first, then the
    /// oldest update, among the due rows of the runnable states that no excluded source holds.
    private func assertClaims(
        _ entries: [UploadBackupSyncQueueEntry], limit: Int, rounds: Int,
        plan expectedPlan: UploadBackupSyncQueueManifestStore.ClaimReadPlan
    ) throws {
        let store = try makeStore()
        defer { store.close() }
        XCTAssertTrue(store.upsertBatch(entries))
        let excluded = [source("discovered-0"), source("queuedForUpload-1")]
        XCTAssertEqual(store.claimReadPlan(claimedAt: now), expectedPlan)
        var remaining = entries.filter {
            UploadBackupSyncQueueManifestStore.runnableStates.contains($0.state.rawValue) && $0.updatedAt <= now
                && !excluded.contains($0.source)
        }
        for _ in 0..<rounds {
            remaining.sort {
                $0.revision.rawValue != $1.revision.rawValue
                    ? $0.revision.rawValue > $1.revision.rawValue : $0.updatedAt < $1.updatedAt
            }
            let expected = remaining.prefix(limit).map(\.source)
            let claimed = try XCTUnwrap(
                store.claimRunnable(limit: limit, claimedAt: now, excludingSourcesOf: excluded))
            XCTAssertEqual(claimed.map(\.source), Array(expected))
            remaining.removeFirst(min(limit, remaining.count))
        }
    }

    func testClaimTakesTheDueRowsOfAllStatesInClaimOrder() throws {
        try assertClaims(
            rows([(.discovered, 40), (.queuedForUpload, 30), (.needsRemoteReconciliation, 5), (.completed, 20)]),
            limit: 7, rounds: 6, plan: .single)
    }

    func testClaimKeepsTheOrderWhenMoreRowsAreDueThanTheSortLimit() throws {
        let count = UploadBackupSyncQueueManifestStore.sortedClaimDueLimit + 200
        try assertClaims(
            rows([(.discovered, count), (.queuedForUpload, 10), (.needsRemoteReconciliation, 4)]),
            limit: 7, rounds: 6,
            plan: .byState(walking: UploadBackupSyncQueueManifestStore.runnableStates))
    }

    func testAClaimWithoutDueRowsReadsNothingAndTakesTheRowsWhenTheyFallDue() throws {
        let store = try makeStore()
        defer { store.close() }
        let later = Date(timeIntervalSince1970: 9_000)
        let entries = (0..<300).map { index in
            UploadBackupSyncQueueEntry(
                source: source("later-\(index)"), revision: UploadBackupRevision(rawValue: Int64(index + 1)),
                originalFilename: "later.heic", state: .discovered, updatedAt: later)
        }
        XCTAssertTrue(store.upsertBatch(entries))
        XCTAssertEqual(store.claimReadPlan(claimedAt: now), UploadBackupSyncQueueManifestStore.ClaimReadPlan.none)
        XCTAssertEqual(store.claimRunnable(limit: 5, claimedAt: now)?.count, 0)
        XCTAssertEqual(
            store.claimReadPlan(claimedAt: later), .byState(walking: UploadBackupSyncQueueManifestStore.runnableStates))
        XCTAssertEqual(store.claimRunnable(limit: 5, claimedAt: later)?.count, 5)
    }

    /// 300 rows are due and 300 newer rows are not: walking the revision index would pass all 300 of them on every claim,
    /// so the state keeps the sorted read. Its claim still follows the rule.
    func testAStateWithManyRowsThatAreNotDueYetIsNotWalked() throws {
        let store = try makeStore()
        defer { store.close() }
        let due = (1...300).map { index in
            UploadBackupSyncQueueEntry(
                source: source("due-\(index)"), revision: UploadBackupRevision(rawValue: Int64(index)),
                originalFilename: "due.heic", state: .discovered, updatedAt: Date(timeIntervalSince1970: 1))
        }
        let later = (1...300).map { index in
            UploadBackupSyncQueueEntry(
                source: source("later-\(index)"), revision: UploadBackupRevision(rawValue: Int64(1_000 + index)),
                originalFilename: "later.heic", state: .discovered, updatedAt: Date(timeIntervalSince1970: 9_000))
        }
        XCTAssertTrue(store.upsertBatch(due + later))
        XCTAssertEqual(
            store.claimReadPlan(claimedAt: now), .byState(walking: ["queuedForUpload", "needsRemoteReconciliation"]))
        let claimed = try XCTUnwrap(store.claimRunnable(limit: 3, claimedAt: now))
        XCTAssertEqual(claimed.map(\.source), [source("due-300"), source("due-299"), source("due-298")])
    }

    /// The plan counts index entries and ignores the exclusion, so 300 rows of one blocked source choose the long-queue
    /// plan; the claim itself still leaves them out and takes the other rows in claim order.
    func testRowsOfAnExcludedSourceStayOutOfTheClaimWhateverThePlanIs() throws {
        let store = try makeStore()
        defer { store.close() }
        let blocked = source("blocked")
        let held = (1...300).map { index in
            UploadBackupSyncQueueEntry(
                source: blocked, revision: UploadBackupRevision(rawValue: Int64(index)), originalFilename: "b.heic",
                state: .discovered, updatedAt: Date(timeIntervalSince1970: 1))
        }
        let others = (1...5).map { index in
            UploadBackupSyncQueueEntry(
                source: source("other-\(index)"), revision: UploadBackupRevision(rawValue: Int64(index)),
                originalFilename: "o.heic", state: .queuedForUpload, updatedAt: Date(timeIntervalSince1970: 1))
        }
        XCTAssertTrue(store.upsertBatch(held + others))
        XCTAssertEqual(
            store.claimReadPlan(claimedAt: now),
            .byState(walking: UploadBackupSyncQueueManifestStore.runnableStates))
        let claimed = try XCTUnwrap(store.claimRunnable(limit: 10, claimedAt: now, excludingSourcesOf: [blocked]))
        XCTAssertEqual(claimed.count, 5)
        XCTAssertEqual(claimed.map(\.source), (1...5).reversed().map { source("other-\($0)") })
    }

    /// A claim with a file claim filter (the macOS folder queue) keeps the one select that reads every due row, whatever
    /// the queue holds: 300 folder rows of a blocked volume are due and the filter refuses them. The claim takes the
    /// other rows in claim order.
    func testAClaimWithAFileFilterKeepsTheSingleRead() throws {
        let store = try makeStore()
        defer { store.close() }
        let blocked = (1...300).map { index in
            UploadBackupSyncQueueEntry(
                source: UploadSourceIdentity(
                    kind: .fileURL, identifier: "/Volumes/X/f\(index).jpg", resource: .primary),
                revision: UploadBackupRevision(rawValue: Int64(index)), originalFilename: "f.jpg",
                state: .discovered, updatedAt: Date(timeIntervalSince1970: 1))
        }
        let others = (1...5).map { index in
            UploadBackupSyncQueueEntry(
                source: source("other-\(index)"), revision: UploadBackupRevision(rawValue: Int64(1_000 + index)),
                originalFilename: "o.heic", state: .discovered, updatedAt: Date(timeIntervalSince1970: 1))
        }
        XCTAssertTrue(store.upsertBatch(blocked + others))
        let filter = BackupFileClaimFilter(
            presentRoots: ["/Volumes/A/"], readableRoots: ["/Volumes/A/"], registeredRoots: nil,
            blockedRoots: ["/Volumes/X/"])
        XCTAssertEqual(store.claimReadPlan(claimedAt: now, admittingFiles: filter), .single)
        XCTAssertEqual(
            store.claimReadPlan(claimedAt: now), .byState(walking: UploadBackupSyncQueueManifestStore.runnableStates))
        let claimed = try XCTUnwrap(
            store.claimRunnable(limit: 10, claimedAt: now, excludingSourcesOf: [], admittingFiles: filter))
        XCTAssertEqual(claimed.map(\.source), (1...5).reversed().map { source("other-\($0)") })
    }

    /// Rows with the same revision and different updates, rows with the same update and different revisions, and rows of
    /// all three states. The order in SQL (the one-select claim, the read of one state) and the order in Swift (the merge
    /// of the claim that reads state by state) agree on the revision, update time and source order.
    func testTheClaimOrderInSqlAndInSwiftAgreeOnTies() throws {
        let table: [(String, UploadBackupSyncQueueState, Int64, TimeInterval)] = [
            ("a", .discovered, 10, 50), ("b", .discovered, 10, 30), ("c", .queuedForUpload, 20, 90),
            ("d", .queuedForUpload, 10, 40), ("e", .needsRemoteReconciliation, 10, 20),
            ("f", .needsRemoteReconciliation, 20, 90 + 1), ("g", .discovered, 5, 30), ("h", .queuedForUpload, 5, 35),
            ("i", .discovered, 20, 10), ("j", .needsRemoteReconciliation, 5, 31),
            // Equal revision and update in two states. The source key orders the tie.
            ("l", .discovered, 15, 60), ("k", .queuedForUpload, 15, 60),
        ]
        let entries = table.map { id, state, revision, update in
            UploadBackupSyncQueueEntry(
                source: source(id), revision: UploadBackupRevision(rawValue: 1_000 + revision),
                originalFilename: "\(id).heic", state: state, updatedAt: Date(timeIntervalSince1970: update))
        }
        let expected = UploadBackupSyncQueueEntry.inClaimOrder(entries, entry: { $0 }).map(\.source)
        XCTAssertEqual(expected.map(\.identifier), ["i", "c", "f", "k", "l", "e", "b", "d", "a", "g", "j", "h"])

        // The one-select claim and the read of one state: the order of the SQL text.
        let single = try makeStore()
        defer { single.close() }
        XCTAssertTrue(single.upsertBatch(entries))
        XCTAssertEqual(single.claimReadPlan(claimedAt: now), .single)
        for state in [UploadBackupSyncQueueState.discovered, .queuedForUpload, .needsRemoteReconciliation] {
            XCTAssertEqual(
                try single.decisionEntries(in: state, updatedBefore: .distantFuture, limit: entries.count)
                    .map(\.source),
                UploadBackupSyncQueueEntry.inClaimOrder(entries.filter { $0.state == state }, entry: { $0 })
                    .map(\.source), "read of \(state.rawValue)")
        }
        XCTAssertEqual(single.claimRunnable(limit: entries.count, claimedAt: now)?.map(\.source), expected)

        // The claim that reads state by state merges in Swift. Older rows in each state push the plan to that read.
        let walked = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(url: tempDir.appendingPathComponent("walked.sqlite")))
        defer { walked.close() }
        let filler = (0..<UploadBackupSyncQueueManifestStore.sortedClaimDueLimit + 1).map { index in
            UploadBackupSyncQueueEntry(
                source: source("filler-\(index)"), revision: UploadBackupRevision(rawValue: Int64(1 + index)),
                originalFilename: "filler.heic", state: .discovered, updatedAt: Date(timeIntervalSince1970: 1))
        }
        XCTAssertTrue(walked.upsertBatch(entries + filler))
        guard case .byState = walked.claimReadPlan(claimedAt: now) else { return XCTFail("the claim reads by state") }
        XCTAssertEqual(walked.claimRunnable(limit: entries.count, claimedAt: now)?.map(\.source), expected)
    }

    func testClaimTiesUseBothSourceKindAndResource() throws {
        let sources: [UploadSourceIdentity] = [
            .init(kind: .fileURL, identifier: "/photos/asset.heic"),
            .init(kind: .photoLibraryAsset, identifier: "!early"),
            .init(kind: .photoLibraryAsset, identifier: "a", resource: .livePairedVideo),
            .init(kind: .photoLibraryAsset, identifier: "a", resource: .photoKit(role: "proxy", ordinal: 0)),
            .init(kind: .photoLibraryAsset, identifier: "a"),
            .init(kind: .photoLibraryAsset, identifier: "z"),
        ]
        let entries = sources.reversed().map {
            UploadBackupSyncQueueEntry(
                source: $0, revision: .init(rawValue: 1), originalFilename: "asset.heic",
                state: .discovered, updatedAt: now)
        }
        XCTAssertEqual(UploadBackupSyncQueueEntry.inClaimOrder(entries, entry: { $0 }).map(\.source), sources)
        let store = try makeStore()
        defer { store.close() }
        XCTAssertTrue(store.upsertBatch(entries))
        XCTAssertEqual(store.claimRunnable(limit: sources.count, claimedAt: now)?.map(\.source), sources)
    }

    /// A read of one runnable state leaves out the sources that a claim leaves out, before its limit applies.
    func testAReadOfAStateLeavesOutTheSourcesThatAClaimLeavesOut() throws {
        let store = try makeStore()
        defer { store.close() }
        let entries = (1...3).map { index in
            UploadBackupSyncQueueEntry(
                source: source("row-\(index)"), revision: UploadBackupRevision(rawValue: Int64(index)),
                originalFilename: "row.heic", state: .discovered, updatedAt: Date(timeIntervalSince1970: 1))
        }
        XCTAssertTrue(store.upsertBatch(entries))
        XCTAssertEqual(
            try store.decisionEntries(in: .discovered, updatedBefore: now, limit: 2).map(\.source),
            [source("row-3"), source("row-2")])
        XCTAssertEqual(
            try store.decisionEntries(
                in: .discovered, updatedBefore: now, limit: 2, excludingSourcesOf: [source("row-3")],
                admittingFiles: nil
            ).map(\.source),
            [source("row-2"), source("row-1")])
    }

    /// The merge and look-ahead use the same source order when revision and update time tie.
    func testRowsThatTieInRevisionAndUpdateUseSourceOrder() {
        let tied = ["x", "y", "z"].map { id in
            UploadBackupSyncQueueEntry(
                source: source(id), revision: UploadBackupRevision(rawValue: 7), originalFilename: "\(id).heic",
                updatedAt: Date(timeIntervalSince1970: 3))
        }
        XCTAssertEqual(
            UploadBackupSyncQueueEntry.inClaimOrder(tied.reversed(), entry: { $0 }).map(\.source.identifier),
            ["x", "y", "z"])
    }

    /// The walked read follows the revision order of the index and sorts at most the rows of one revision, with and
    /// without statistics. This is the property the claim relies on; which index a sorted read picks is up to SQLite
    /// and is not checked (the claim order is).
    func testTheWalkedReadSortsOnlyTheRowsOfOneRevision() throws {
        let store = try makeStore()
        defer { store.close() }
        let entries = (1...300).map { index in
            UploadBackupSyncQueueEntry(
                source: source("big-\(index)"), revision: UploadBackupRevision(rawValue: Int64(index)),
                originalFilename: "big.heic", state: .discovered, updatedAt: Date(timeIntervalSince1970: 1))
        }
        XCTAssertTrue(store.upsertBatch(entries))
        XCTAssertTrue(store.holdUpload(of: entries[299].source, revision: entries[299].revision))
        func assertPlan() {
            let walked = store.runnableReadPlan(of: "discovered", walking: true)
            XCTAssertFalse(walked.contains("USE TEMP B-TREE FOR ORDER BY"), "no full sort: \(walked)")
            // Only the tie-break is sorted ("LAST TERM OF ORDER BY", in an older SQLite "RIGHT PART OF ORDER BY").
            XCTAssertTrue(walked.contains("OF ORDER BY"), "only the tie-break is sorted: \(walked)")
            XCTAssertTrue(
                walked.contains("SEARCH h USING PRIMARY KEY (source_kind=? AND source_id=? AND revision_us=?)"),
                "one lookup for each row, whatever number of files is held: \(walked)")
        }
        assertPlan()
        var handle: OpaquePointer?
        let url = tempDir.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)
        XCTAssertEqual(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "ANALYZE;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        assertPlan()
    }
}
