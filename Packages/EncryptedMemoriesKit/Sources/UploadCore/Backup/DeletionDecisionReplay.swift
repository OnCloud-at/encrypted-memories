import Foundation
import PhotosCore

/// The exact revisions covered by one recorded choice. It shares the choice's journal line.
public struct DeletionDecisionIntent: Sendable, Equatable, Codable {
    public let id: UUID
    public let revisions: [UploadBackupRevision]

    public init(id: UUID = UUID(), revisions: [UploadBackupRevision]) {
        self.id = id
        self.revisions = Set(revisions).sorted()
    }
}

/// Scalar columns for one revision of a decision, independent of the journal's file format.
public struct DeletionDecisionRow: Sendable, Equatable {
    public enum Choice: String, Sendable { case keepDeleted, backUpAgain }

    public let decisionID: UUID
    public let sourceKind: UploadSourceIdentity.Kind
    public let sourceID: String
    public let resource: String
    public let choice: Choice
    public let reopenedRevision: Int64?
    public let revision: Int64

    public var source: UploadSourceIdentity {
        UploadSourceIdentity(kind: sourceKind, identifier: sourceID, resource: .init(rawValue: resource))
    }

    /// Converts one decoded line without accessing a store. Malformed intents remain unreadable, never absent.
    public static func rows(key: String, entry: EditReplacementJournalEntry) throws -> [Self] {
        guard let intent = entry.deletionDecision else { return [] }
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 3, let kind = UploadSourceIdentity.Kind(rawValue: String(parts[0])),
            let resource = parts.last, !resource.isEmpty, !intent.revisions.isEmpty,
            (entry.keptDeleted == true) != (entry.backUpAgainRevision != nil),
            entry.backUpAgainRevision.map({ intent.revisions.contains($0) }) ?? true
        else { throw UploadError.internalFailure(.localStateUnavailable) }
        return intent.revisions.map {
            Self(
                decisionID: intent.id, sourceKind: kind,
                sourceID: parts.dropFirst().dropLast().joined(separator: "|"), resource: String(resource),
                choice: entry.keptDeleted == true ? .keepDeleted : .backUpAgain,
                reopenedRevision: entry.backUpAgainRevision?.rawValue, revision: $0.rawValue)
        }
    }

    /// The decision and its replay use the same target states and existing localized reason.
    public var update: UploadBackupSyncQueueManifestStore.StateUpdate {
        UploadBackupSyncQueueManifestStore.StateUpdate(
            revision: .init(rawValue: revision),
            state: choice == .keepDeleted
                ? .skippedRemoteDeletion
                : revision == reopenedRevision ? .discovered : .dismissedFailure,
            lastError: choice == .keepDeleted
                ? BackupIssueRecord(
                    kind: .remoteDeletion, detail: L10n.string("backup.state_skipped_remote_deletion")
                ).persistedValue : nil)
    }
}

/// The file-backed intent log. A database can later supply the same decision rows.
public protocol DeletionDecisionLog: Sendable {
    @discardableResult
    func recordDeletionDecision(
        _ choice: EditReplacementDeletionChoice, revisions: [UploadBackupRevision], for source: UploadSourceIdentity
    ) throws -> DeletionDecisionIntent
    /// One lookup per pending key; an unreadable intent must not hide another key.
    func pendingDeletionDecisionSources() -> [StoreLookup<UploadSourceIdentity>]
    /// The rows of exactly one intent, or none. `apply` writes all rows under the source and the intent of the first
    /// row, so a backend must never mix rows of two intents or two sources in one result.
    func pendingDeletionDecision(for source: UploadSourceIdentity) throws -> [DeletionDecisionRow]
    func settleDeletionDecision(id: UUID, for source: UploadSourceIdentity) throws
}

public enum DeletionDecisionReplay {
    /// Records the intent before the queue transaction. A failed read of the recorded rows or a failed transaction
    /// takes both intent and choice back and throws the local-state error. When this choice replaced an earlier intent
    /// that was not applied (`prepareLatestChoice`), it stays instead: a take-back would bring the earlier choice back,
    /// and the latest choice is the one that a replay applies.
    @discardableResult
    public static func record(
        _ choice: EditReplacementDeletionChoice, revisions: [UploadBackupRevision], for source: UploadSourceIdentity,
        queue: UploadBackupSyncQueueManifestStore, journal: any EditReplacementJournaling, at date: Date,
        log: BackgroundWorkLog = .system, expected: [UploadBackupRevision: BackupProblemSnapshot.Key]? = nil
    ) throws -> Bool {
        if let expected,
            try queue.decision(source, choice.keptDeleted == true ? .keepDeleted : .backUpAgain) != expected
        {
            return false
        }
        let replaced = expected == nil ? nil : try prepareLatestChoice(for: source, queue: queue, journal: journal)
        let previous = journal.entry(for: source).deletionChoice
        let intent = try PhotoPerformanceSignposts.database.interval("BackupDecisionJournal") {
            try journal.recordDeletionDecision(choice, revisions: revisions, for: source)
        }
        var written = choice
        written.deletionDecision = intent
        var stale = false
        do {
            let rows = try journal.pendingDeletionDecision(for: source)
            guard rows.first?.decisionID == intent.id else { throw SQLiteStoreUnknownReadError() }
            stale = try !queue.applyDecision(rows, expected: expected, at: date)
            if stale { throw SQLiteStoreUnknownReadError() }
        } catch {
            if previous.deletionDecision == nil || stale {
                do {
                    try journal.restoreDeletionChoice(previous, ifStill: written, for: source)
                    if stale { return false }
                } catch {
                    log.notice(
                        .photoBackup, "decision.choiceNotRestored",
                        [(.init("choice"), .word(choice.keptDeleted == true ? "keepDeleted" : "backUpAgain"))])
                }
            } else {
                // The new choice replaced an earlier intent and stays recorded, so the next start applies it.
                log.notice(
                    .photoBackup, "decision.choiceKept",
                    [(.init("choice"), .word(choice.keptDeleted == true ? "keepDeleted" : "backUpAgain"))])
            }
            throw UploadError.internalFailure(.localStateUnavailable)
        }
        // A failed settle only costs another idempotent replay; the queue already holds the complete choice.
        try? journal.settleDeletionDecision(id: intent.id, for: source)
        if let replaced {
            log.notice(.photoBackup, "decision.replaced", [(.init("reason"), .word(replaced.logWord))])
        }
        if expected == nil { queue.notifyDecisions([source]) }
        return true
    }

    /// One intent has no suspension point. Unknown reads or failed writes retain the whole intent for retry.
    public static func apply(
        _ rows: [DeletionDecisionRow], queue: UploadBackupSyncQueueManifestStore,
        journal: any DeletionDecisionLog, at date: Date
    ) throws {
        guard let first = rows.first else { return }
        if try queue.applyDecision(rows, expected: nil, at: date) { queue.notifyDecisions([first.source]) }
        try journal.settleDeletionDecision(id: first.decisionID, for: first.source)
    }

    /// Why a new choice replaced the earlier intent of its photo without applying it.
    public enum ReplacedIntent: Sendable {
        case notApplied, unreadable

        /// The background-log word; it names no photo.
        public var logWord: StaticString {
            switch self {
            case .notApplied: "notApplied"
            case .unreadable: "unreadable"
            }
        }
    }

    /// A committed or superseded intent no longer has the same eligible revisions. Settle it without a queue write.
    /// A still applicable or unreadable intent is replaced by the new choice on the same journal line.
    public static func prepareLatestChoice(
        for source: UploadSourceIdentity, queue: UploadBackupSyncQueueManifestStore, journal: any DeletionDecisionLog
    ) throws -> ReplacedIntent? {
        let rows: [DeletionDecisionRow]
        do { rows = try journal.pendingDeletionDecision(for: source) } catch { return .unreadable }
        guard let first = rows.first else { return nil }
        let current = try queue.decision(source, first.choice)
        if Set(current.keys.map(\.rawValue)) == Set(rows.map(\.revision)) { return .notApplied }
        try journal.settleDeletionDecision(id: first.decisionID, for: source)
        return nil
    }

    /// Replays each pending key independently, retaining unreadable intents and intents whose apply failed, for example
    /// on a store with a recorded failure. Cancellation or `shouldStop` stops between atomic sources, as in the
    /// thumbnail coverage refresh. With no intent the pending index avoids scanning historical entries.
    @MainActor
    public static func run(
        queue: UploadBackupSyncQueueManifestStore, journal: any DeletionDecisionLog, at date: Date,
        log: BackgroundWorkLog = .system, shouldStop: @MainActor () -> Bool = { false }
    ) async -> Bool {
        var complete = true
        for lookup in journal.pendingDeletionDecisionSources() {
            guard !Task.isCancelled, !shouldStop() else { return false }
            switch lookup {
            case .found(let source):
                do {
                    try queue.decisionLock.withLock {
                        try apply(
                            try journal.pendingDeletionDecision(for: source), queue: queue, journal: journal, at: date)
                    }
                } catch {
                    complete = false
                    log.notice(.photoBackup, "decision.replayKept", [(.init("reason"), .word("notApplied"))])
                }
            // The file store lists only keys whose entry holds an intent, so it never answers absent here.
            case .unknown, .absent:
                complete = false
                log.notice(.photoBackup, "decision.replayKept", [(.init("reason"), .word("unreadable"))])
            }
            await Task.yield()
        }
        return complete
    }
}

extension UploadBackupSyncQueueEntry {
    /// The row waits for the person's question: Keep Deleted or Back Up Again.
    public var waitsForDeletionQuestion: Bool {
        state == .failedPermanent && BackupIssueRecord.decode(lastError)?.kind == .deletedElsewhere
    }

    /// The row ended without an upload because the photo is deleted in Proton Drive, by the check or by Keep Deleted.
    public var endedDeletedInProton: Bool { state == .skippedRemoteDeletion }

    /// Whether a recorded choice still applies to this row. Both choices apply to a row that waits for the question.
    /// Only Back Up Again applies to a row that ended deleted in Proton: Keep Deleted has nothing left to keep.
    public func acceptsDeletionChoice(_ choice: DeletionDecisionRow.Choice) -> Bool {
        waitsForDeletionQuestion || (choice == .backUpAgain && endedDeletedInProton)
    }
}
