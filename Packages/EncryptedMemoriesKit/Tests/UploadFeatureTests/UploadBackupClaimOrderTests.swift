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
        func assertPlan() {
            let walked = store.runnableReadPlan(of: "discovered", walking: true)
            XCTAssertFalse(walked.contains("USE TEMP B-TREE FOR ORDER BY"), "no full sort: \(walked)")
            // Only the tie-break is sorted ("LAST TERM OF ORDER BY", in an older SQLite "RIGHT PART OF ORDER BY").
            XCTAssertTrue(walked.contains("OF ORDER BY"), "only the tie-break is sorted: \(walked)")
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
