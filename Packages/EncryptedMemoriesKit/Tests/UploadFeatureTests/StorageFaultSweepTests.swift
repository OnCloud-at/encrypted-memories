import Foundation
import UploadCore
import XCTest

/// Runs the fault-injection sweep over every registered storage operation (#1141), and proves with deliberately flawed
/// probe operations that each fixed rule catches its class of defect.
final class StorageFaultSweepTests: XCTestCase {
    /// The points of each registered case in its fault-free run. A change that drops a pass, a statement or a fault
    /// target of a case changes its count; update the count only together with the reason in the change.
    private static let pointCounts: [String: Int] = [
        "catalog.upsertBatch": 5, "catalog.fullScan": 72, "catalog.changeScan": 17, "catalog.missingSources": 32,
        "catalog.lateRenders": 20,
        // 79 points before the one-time burst-series re-scan trigger. The trigger round added +6
        // (marker read, marker + owed flag written in one transaction); r3 adds +1 point over the
        // previous round (85 -> 86, the scan-epoch resume-point read), so +7 in total since the 79.
        "catalog.expiredHistory": 86,
        "journal.editReplacement.update": 1,
        "journal.editReplacement.compact": 2, "journal.editReplacement.create": 2, "journal.revert.save": 1,
        "journal.revert.remove": 1, "journal.series.save": 1, "journal.series.remove": 1,
        "journal.exactDuplicateMerge.record": 1, "journal.exactDuplicateMerge.clear": 1,
        // A fresh decision checks health and reads the whole photo before writing (+2). Replay and preparation
        // read both revisions together (-1 each). Replacement adds both changes (+1), settlement only prepares (-1).
        "backup.resolveRemoteDeletion.keep": 9, "backup.resolveRemoteDeletion.backUpAgain": 9,
        "backup.replayRemoteDeletion.keep": 8, "backup.replayRemoteDeletion.backUpAgain": 8, "fingerprints.store": 9,
        "fingerprints.storeSizes": 9, "fingerprints.advance": 9, "fingerprints.discontinuity": 5,
        "trashedSeries.record": 12,
        "trashedSeries.update": 10, "trashedSeries.finish": 10, "catalog.lateRenderScan": 13,
        "backup.replaceRemoteDeletion.keep": 11, "backup.replaceRemoteDeletion.backUpAgain": 11,
        "backup.settleRemoteDeletion.keep": 4, "backup.settleRemoteDeletion.backUpAgain": 4,
        "localReadFailureHints.insert": 4, "localReadFailureHints.remove": 4,
        "localReadFailureHints.saveSweepCursor": 3,
        "deviceRoot.beginCreate": 3, "deviceRoot.markDispatchAttempted": 3, "deviceRoot.finishCreate": 3,
        // 174 points before three changes of the queue reads: +2 for the second statement of the pass's summary (read in
        // two statements), +3 for the probe of each claim (the claim counted the due rows first) and +4 for the begin
        // and the commit of the read transaction around each of the two summary reads of the pass.
        // Three handoff writes now also read their pre-write source state. The recorder's final handoff read moved
        // inside each transaction, which keeps the read in the sweep and makes a disagreement roll back the write.
        "backup.runUntilDrained": 186, "backup.executionLock": 9, "manualUpload.library": 14,
        // The exclusion only writes the queue decision. Earlier dispatches settle in a separate transaction.
        "pending.exclude": 14, "pending.settleOlderMove": 10,
        // One query reads both sources with carried refusals.
        "albumSync.refusals.writeBack": 7,
        "albumSync.mapping.upsert": 2, "albumSync.selections.write": 3, "albumSync.lastRun.write": 1,
    ]

    func testEncodedIssueComparisonKeepsAllFieldsValuesAndArrayOrder() {
        let prefix = "encryptedmemories-backup-issue-v1:"
        func record(_ json: String) -> String { prefix + Data(json.utf8).base64EncodedString() }
        let first = record(#"{"kind":"remoteDeletion","detail":"same","future":{"a":[1,3],"b":2}}"#)
        let reordered = record(#"{"future":{"b":2,"a":[1,3]},"detail":"same","kind":"remoteDeletion"}"#)
        XCTAssertEqual(canonicalJSON(first), canonicalJSON(reordered))
        for changed in [
            #"{"kind":"deletedElsewhere","detail":"same","future":{"a":[1,3],"b":2}}"#,
            #"{"kind":"remoteDeletion","detail":"different","future":{"a":[1,3],"b":2}}"#,
            #"{"kind":"remoteDeletion","detail":"same","future":{"a":[3,1],"b":2}}"#,
            #"{"kind":"remoteDeletion","detail":"same","future":{"a":[1,3],"b":3}}"#,
            #"{"kind":"remoteDeletion","detail":"same","future":{"a":[1,3],"b":2},"extra":true}"#,
        ] { XCTAssertNotEqual(canonicalJSON(first), canonicalJSON(record(changed))) }
        for invalid in [prefix + "not-base64!", record("not JSON"), "other:" + first] {
            XCTAssertEqual(canonicalJSON(invalid), invalid)
            XCTAssertNotEqual(canonicalJSON(first), canonicalJSON(invalid))
        }
        XCTAssertNotEqual(canonicalJSON(prefix + "not-base64!"), canonicalJSON(prefix + "different-invalid!"))
        XCTAssertEqual(canonicalJSON(#"{"a":1,"b":2}"#), canonicalJSON(#"{"b":2,"a":1}"#))
    }

    /// One assertion over all cases, so a failing case never hides behind an earlier one in the test log.
    func testEveryRegisteredOperationKeepsTheRulesAtEveryPoint() async throws {
        XCTAssertFalse(storageFaultCases.isEmpty)
        // The backup run has its own files, clock and fake remote. Keep its fault points in order and
        // overlap only this run with the other cases, which can share fixture paths with each other.
        let groups = Dictionary(grouping: storageFaultCases) { $0 is BackupRunCase }
        async let backup = Self.sweep(groups[true] ?? [], pointCounts: Self.pointCounts)
        let rest = await Self.sweep(groups[false] ?? [], pointCounts: Self.pointCounts)
        let reports = await rest + backup
        XCTAssertEqual(reports.map(\.id).sorted(), Self.pointCounts.keys.sorted(), "every pinned case runs once")
        let findings = reports.flatMap(\.findings)
        XCTAssertTrue(findings.isEmpty, "\n" + findings.joined(separator: "\n"))
    }

    func testACaseThatCannotCompleteDoesNotHideTheOthers() async throws {
        let reports = await Self.sweep([
            ProbeCase(flaw: .failsWithoutAFault), ProbeCase(flaw: .deleteBeforeReplace),
        ])
        let findings = reports.flatMap(\.findings)
        XCTAssertEqual(findings.count, 2, findings.joined(separator: "\n"))
        XCTAssertTrue(findings.first?.hasPrefix("probe.failsWithoutAFault did not complete: ") ?? false)
        XCTAssertTrue(findings.last?.hasPrefix("probe.deleteBeforeReplace violates the rules:") ?? false)
    }

    /// Sweeps every case. A case whose sweep throws becomes a finding and never stops the cases after it. With
    /// `pointCounts`, a case whose fault-free run has another number of points is a finding too.
    private static func sweep(
        _ cases: [any StorageFaultCase], pointCounts: [String: Int]? = nil
    ) async -> [(id: String, findings: [String])] {
        var reports: [(id: String, findings: [String])] = []
        for faultCase in cases {
            var findings: [String] = []
            do {
                let report = try await StorageFaultSweep.run(faultCase)
                print(
                    "storage-fault-sweep \(faultCase.id): \(report.points.count) points, "
                        + "\(report.accepted.count) accepted, " + String(format: "%.2f s", report.seconds))
                for accepted in report.accepted { print("  \(accepted)") }
                if report.points.isEmpty { findings.append("\(faultCase.id) runs no point on its stores") }
                if let pointCounts, pointCounts[faultCase.id] != report.points.count {
                    findings.append(
                        "\(faultCase.id) runs \(report.points.count) points, pinned: "
                            + (pointCounts[faultCase.id].map(String.init) ?? "none"))
                }
                if !report.violations.isEmpty {
                    findings.append(
                        "\(faultCase.id) violates the rules:\n"
                            + report.violations.map(\.description).joined(separator: "\n"))
                }
            } catch {
                findings.append("\(faultCase.id) did not complete: \(error)")
            }
            reports.append((faultCase.id, findings))
        }
        return reports
    }

    func testACorrectOperationKeepsEveryRule() async throws {
        try await assertSweep(of: .correct, violates: [:])
    }

    func testTheDeviceRootCaseDeclaresItsPendingIntentAndSelectedRoot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let faultCase = DeviceRootEnrollmentCase(id: "deviceRoot.finishCreate", step: .finishCreate)
        let remote = StorageFaultRemote()
        XCTAssertEqual(try faultCase.state(in: directory).records["device root intent"], Set<String>())

        try await faultCase.seed(in: directory, remote: remote)
        XCTAssertEqual(
            try faultCase.state(in: directory).records["device root intent"],
            Set(["pending:claim", "selected:computer#device#folder#claim"]))

        let world = try faultCase.open(directory, remote: remote)
        let succeeded = await faultCase.run(world)
        faultCase.close(world)

        XCTAssertTrue(succeeded)
        XCTAssertEqual(
            try faultCase.state(in: directory).records["device root intent"],
            Set(["selected:computer#device#folder#claim"]))
    }

    func testTwoTransactionsForOneChangeBreakAllOrNothing() async throws {
        try await assertSweep(of: .splitTransaction, violates: [.allOrNothing: [.failedRun, .crashImage]])
    }

    func testACompensationThatACrashSkipsLeavesAHalfWrittenCrashImage() async throws {
        try await assertSweep(of: .compensatesWhileRunning, violates: [.allOrNothing: [.crashImage]])
    }

    func testDeletingBeforeTheReplacementLosesARecord() async throws {
        try await assertSweep(of: .deleteBeforeReplace, violates: [.noLoss: [.failedRun, .crashImage]])
    }

    func testUploadingWithoutCheckingTheReceiptUploadsTwice() async throws {
        try await assertSweep(
            of: .uploadWithoutReceiptCheck,
            violates: [.noDuplicateUpload: [.restartAfterFailure, .restartFromCrashImage]])
    }

    func testAnOperationThatIsNotIdempotentDoesNotConverge() async throws {
        try await assertSweep(
            of: .notIdempotent, violates: [.restartConverges: [.restartAfterFailure, .restartFromCrashImage]])
    }

    func testAnOperationThatFailsWhenItsWorkIsDoneDoesNotConverge() async throws {
        try await assertSweep(
            of: .failsWhenAlreadyDone, violates: [.restartConverges: [.restartAfterFailure, .restartFromCrashImage]])
    }

    func testAnIgnoredFailureIsNoSuccess() async throws {
        try await assertSweep(of: .ignoresFailure, violates: [.honestOutcome: [.failedRun]])
    }

    func testARunThatEndsBeforeItsLastStatementFailsTheSweep() async throws {
        try await assertSweep(of: .changesItsStatements, violates: [.faultDidNotFire: [.failedRun]])
    }

    func testAStatementOrderThatChangesBetweenRunsFailsTheSweep() async throws {
        try await assertSweep(of: .reordersItsStatements, violates: [.faultHitAnotherStatement: [.failedRun]])
    }

    func testAStoreThatCannotOpenTheWALOfAKilledProcessDoesNotConverge() async throws {
        try await assertSweep(of: .cannotOpenAfterCrash, violates: [.restartConverges: [.restartFromCrashImage]])
    }

    func testAnItemWrittenBeforeItsQueueRowIsNeverQueuedAfterACrash() async throws {
        try await assertSweep(
            of: .marksDoneBeforeQueueing,
            violates: [.restartConverges: [.restartAfterFailure, .restartFromCrashImage]])
    }

    func testTheCreateCaseNeedsItsAcceptedBarrierOutcomeAndKeepsItVisible() async throws {
        var withoutAcceptance = EditReplacementJournalCreateCase()
        withoutAcceptance.acceptsIgnoredBarrierFailure = false

        let strict = try await StorageFaultSweep.run(withoutAcceptance)
        let accepting = try await StorageFaultSweep.run(EditReplacementJournalCreateCase())

        XCTAssertEqual(
            strict.violatedChecks,
            ["\(StorageFaultRule.honestOutcome.rawValue), \(StorageFaultPhase.failedRun.rawValue)"])
        XCTAssertEqual(strict.violations.map(\.statement), ["replace \(EditReplacementJournalFileStore.fileName)"])
        XCTAssertTrue(accepting.violations.isEmpty, accepting.violations.map(\.description).joined(separator: "\n"))
        XCTAssertEqual(
            accepting.accepted.map(\.description),
            strict.violations.map {
                "accepted: \($0) — A failed barrier write after the first line is ignored today; owner decision on #1149."
            },
            "still reported, with its reason")
    }

    /// The model table of the sweep reports a failed read instead of an absent row, so a modeled store never decides
    /// on a read that failed.
    func testTheModelTableReportsAFailedReadInsteadOfAnAbsentRow() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let table = try StorageFaultTable(url: url)
        defer { table.close() }
        XCTAssertEqual(table.insertIfAbsent("asset-1#1", value: "settled"), true)

        let valueFault = try SQLiteReadInterrupt(in: table, matching: "SELECT value FROM item")
        XCTAssertThrowsError(try table.value(of: "asset-1#1"))
        XCTAssertTrue(valueFault.fired)
        valueFault.stop()
        let prefixFault = try SQLiteReadInterrupt(in: table, matching: "SELECT 1 FROM item")
        XCTAssertThrowsError(try table.hasKey(withPrefix: "asset-1#"))
        XCTAssertTrue(prefixFault.fired)
        prefixFault.stop()

        XCTAssertEqual(try table.value(of: "asset-1#1"), "settled")
        XCTAssertEqual(try table.value(of: "asset-2#1"), nil)
        XCTAssertEqual(try table.hasKey(withPrefix: "asset-1#"), true)
        XCTAssertEqual(try table.hasKey(withPrefix: "asset-2#"), false)
    }

    func testAnAcceptanceCoversOnlyItsOwnPointAndMustOccur() async throws {
        let points = try await StorageFaultSweep.run(ProbeCase(flaw: .ignoresFailure)).points
        XCTAssertEqual(points.count, 3, "BEGIN, UPDATE and COMMIT")
        let probe = ProbeCase(
            flaw: .ignoresFailure,
            acceptances: [
                StorageFaultAcceptance(rule: .honestOutcome, phase: .failedRun, point: points[1], reason: "test"),
                StorageFaultAcceptance(rule: .honestOutcome, phase: .failedRun, point: "no such point", reason: "test"),
            ])

        let report = try await StorageFaultSweep.run(probe)

        XCTAssertEqual(report.accepted.map(\.violation.statement), [points[1]])
        XCTAssertEqual(
            Set(report.violations.map { "\($0.rule.rawValue) \($0.statement)" }),
            [
                "\(StorageFaultRule.honestOutcome.rawValue) \(points[0])",
                "\(StorageFaultRule.honestOutcome.rawValue) \(points[2])",
                "\(StorageFaultRule.acceptanceMismatch.rawValue) no such point",
            ])
    }

    func testAnAcceptanceThatCoversTwoViolationsAcceptsNeither() async throws {
        let points = try await StorageFaultSweep.run(ProbeCase(flaw: .ignoresFailureOfARepeatedStatement)).points
        XCTAssertEqual(points.count, 2, "the same UPDATE twice")
        XCTAssertEqual(points.first, points.last)
        let probe = ProbeCase(
            flaw: .ignoresFailureOfARepeatedStatement,
            acceptances: [
                StorageFaultAcceptance(rule: .honestOutcome, phase: .failedRun, point: points[0], reason: "test")
            ])

        let report = try await StorageFaultSweep.run(probe)

        XCTAssertTrue(report.accepted.isEmpty)
        XCTAssertEqual(
            report.violations.filter { $0.rule == .honestOutcome && $0.phase == .failedRun }.count, 2,
            "both violations stay")
        XCTAssertEqual(
            report.violations.filter { $0.rule == .acceptanceMismatch }.map(\.detail),
            ["\(StorageFaultRule.honestOutcome.rawValue) is accepted here and occurred 2 times"])
    }

    private func assertSweep(
        of flaw: ProbeCase.Flaw, violates expected: [StorageFaultRule: [StorageFaultPhase]],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let report = try await StorageFaultSweep.run(ProbeCase(flaw: flaw))
        XCTAssertGreaterThan(report.points.count, 0, "the probe runs points", file: file, line: line)
        let checks = expected.flatMap { rule, phases in phases.map { "\(rule.rawValue), \($0.rawValue)" } }
        XCTAssertEqual(
            report.violatedChecks, Set(checks), report.violations.map(\.description).joined(separator: "\n"),
            file: file, line: line)
    }
}

/// Probe operations on two `StorageFaultTable` stores, `item` and `queue`. Each flaw except `correct` violates exactly
/// one rule of the sweep.
private struct ProbeCase: StorageFaultCase {
    enum Flaw {
        /// One transaction that is safe to run again.
        case correct
        /// One change written in two transactions.
        case splitTransaction
        /// Two transactions that undo the first one when the second fails, which a crash skips.
        case compensatesWhileRunning
        /// A replacement that deletes the old record first, in its own transaction.
        case deleteBeforeReplace
        /// An upload that does not look for the receipt of an earlier upload.
        case uploadWithoutReceiptCheck
        /// A counter that a second run increments again.
        case notIdempotent
        /// An insert that fails when its row already exists.
        case failsWhenAlreadyDone
        /// An operation that reports success after a failed write.
        case ignoresFailure
        /// An operation that reports success after a failed write, whose two writes have the same text.
        case ignoresFailureOfARepeatedStatement
        /// An operation whose first run ends with a read that later runs leave out.
        case changesItsStatements
        /// An operation whose later runs write the same two rows in the opposite order.
        case reordersItsStatements
        /// A store that refuses to open while the WAL of a killed process holds frames.
        case cannotOpenAfterCrash
        /// An operation that reports failure even without a fault, so its sweep cannot run.
        case failsWithoutAFault
        /// An item written before its queue row, while a later run queues only items that it adds (#352).
        case marksDoneBeforeQueueing
    }

    struct World {
        let store: StorageFaultTable
        let queue: StorageFaultTable
        let remote: StorageFaultRemote
    }

    let flaw: Flaw
    var acceptances: [StorageFaultAcceptance] = []
    private let runs = RunCounter()
    var id: String { "probe.\(flaw)" }
    var atomicity: StorageFaultAtomicity {
        switch flaw {
        case .correct, .splitTransaction, .compensatesWhileRunning, .ignoresFailure,
            .ignoresFailureOfARepeatedStatement:
            return .allOrNothing
        case .deleteBeforeReplace, .uploadWithoutReceiptCheck, .notIdempotent, .failsWhenAlreadyDone,
            .changesItsStatements, .reordersItsStatements, .cannotOpenAfterCrash, .marksDoneBeforeQueueing,
            .failsWithoutAFault:
            return .convergesAfterRestart
        }
    }

    func seed(in directory: URL, remote: StorageFaultRemote) async throws {
        let world = try open(directory, remote: remote)
        defer { close(world) }
        XCTAssertTrue(world.store.execute("INSERT INTO item VALUES('a','1'),('b','1');"))
    }

    func open(_ directory: URL, remote: StorageFaultRemote) throws -> World {
        let wal = directory.appendingPathComponent("item.sqlite-wal")
        // A WAL holds frames once it is longer than its 32-byte header.
        let walSize = (try? FileManager.default.attributesOfItem(atPath: wal.path)[.size] as? Int) ?? 0
        if flaw == .cannotOpenAfterCrash, walSize > 32 {
            throw StorageFaultSweepError("the probe store does not open an unrecovered WAL")
        }
        return World(
            store: try StorageFaultTable(url: directory.appendingPathComponent("item.sqlite")),
            queue: try StorageFaultTable(url: directory.appendingPathComponent("queue.sqlite")), remote: remote)
    }

    func faultTargets(of world: World) -> [Any] { [world.store, world.queue] }

    func run(_ world: World) async -> Bool {
        let store = world.store
        switch flaw {
        case .correct:
            return store.execute(
                "BEGIN IMMEDIATE; UPDATE item SET value='2' WHERE key='a'; "
                    + "INSERT OR REPLACE INTO item VALUES('c','2'); COMMIT;")
        case .splitTransaction:
            return store.execute("UPDATE item SET value='2' WHERE key='a';")
                && store.execute("UPDATE item SET value='2' WHERE key='b';")
        case .compensatesWhileRunning:
            guard store.execute("UPDATE item SET value='2' WHERE key='a';") else { return false }
            guard store.execute("UPDATE item SET value='2' WHERE key='b';") else {
                store.execute("UPDATE item SET value='1' WHERE key='a';")
                return false
            }
            return true
        case .deleteBeforeReplace:
            return store.execute("DELETE FROM item WHERE key='a';")
                && store.execute("INSERT INTO item VALUES('a','2');")
        case .uploadWithoutReceiptCheck:
            world.remote.recordUpload("a")
            return store.execute("INSERT OR REPLACE INTO item VALUES('receipt','a');")
        case .notIdempotent:
            return store.execute("UPDATE item SET value=value||'+' WHERE key='a';")
                && store.execute("UPDATE item SET value='2' WHERE key='b';")
        case .failsWhenAlreadyDone:
            return store.execute("INSERT INTO item VALUES('c','2');") && store.execute("SELECT count(*) FROM item;")
        case .ignoresFailure:
            store.execute("BEGIN IMMEDIATE; UPDATE item SET value='2'; COMMIT;")
            return true
        case .ignoresFailureOfARepeatedStatement:
            store.execute("UPDATE item SET value=value||'+' WHERE key='a';")
            store.execute("UPDATE item SET value=value||'+' WHERE key='a';")
            return true
        case .changesItsStatements:
            let first = runs.next() == 0
            return store.execute("UPDATE item SET value='2' WHERE key='a';")
                && store.execute("UPDATE item SET value='2' WHERE key='b';")
                && (!first || store.execute("SELECT count(*) FROM item;"))
        case .reordersItsStatements:
            let order = runs.next() == 0 ? ["a", "b"] : ["b", "a"]
            return order.allSatisfy { store.execute("UPDATE item SET value='2' WHERE key='\($0)';") }
        case .cannotOpenAfterCrash:
            return store.execute("UPDATE item SET value='2' WHERE key='a';")
                && store.execute("UPDATE item SET value='2' WHERE key='b';")
        case .failsWithoutAFault:
            return false
        case .marksDoneBeforeQueueing:
            guard let added = store.insertIfAbsent("c", value: "2") else { return false }
            return !added || world.queue.insertIfAbsent("c") != nil
        }
    }

    func close(_ world: World) {
        world.store.close()
        world.queue.close()
    }

    func state(in directory: URL) throws -> StorageFaultState {
        var state = StorageFaultState()
        for name in ["item", "queue"] {
            let url = directory.appendingPathComponent("\(name).sqlite")
            try state.addSQLiteTables(of: url)
            try state.addRecords(name, of: url, sql: "SELECT key FROM item;")
        }
        return state
    }
}

private final class RunCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// The number of earlier runs.
    func next() -> Int {
        lock.withLock {
            defer { count += 1 }
            return count
        }
    }
}
