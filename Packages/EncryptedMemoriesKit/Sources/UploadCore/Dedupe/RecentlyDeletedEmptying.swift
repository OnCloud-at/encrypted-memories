import Foundation
import PhotosCore

/// Protects the last copy of an unresolved duplicate group while Recently Deleted is emptied.
public enum RecentlyDeletedEmptying {
    public struct PendingMergeCheck: Error, Equatable {
        public enum Reason: Sendable, Equatable { case mergeWaits, journalUnreadable, unknown }
        public let reason: Reason
        public init(reason: Reason = .unknown) { self.reason = reason }
    }

    public enum Prompt: Equatable, Sendable {
        case checking, confirm, failed(PendingMergeCheck.Reason)

        public static func prepare(
            includesProtonTrash: Bool, checkingMergesWith duplicates: (any ExactDuplicateMerging)?,
            accountDataDirectory: URL?
        ) async -> Self {
            guard includesProtonTrash else { return .confirm }
            do {
                try await checkingMerges(duplicates, accountDataDirectory: accountDataDirectory) {}
                return .confirm
            } catch {
                return failure(error)
            }
        }

        public static func failure(_ error: any Error) -> Self {
            .failed((error as? PendingMergeCheck)?.reason ?? .unknown)
        }
    }

    public static func empty(
        _ trash: any TrashProvider, checkingMergesWith duplicates: (any ExactDuplicateMerging)?,
        accountDataDirectory: URL?, beforeEmpty: @MainActor () async throws -> Void = {}
    ) async throws {
        try await checkingMerges(duplicates, accountDataDirectory: accountDataDirectory) {
            try Task.checkCancellation()
            try await beforeEmpty()
            try Task.checkCancellation()
            try await trash.emptyTrash()
        }
    }

    /// The question releases the merge lock. Confirmation must acquire it and check again before either removal.
    private static func checkingMerges(
        _ duplicates: (any ExactDuplicateMerging)?, accountDataDirectory: URL?, perform: () async throws -> Void
    ) async throws {
        func blocker() -> PendingMergeCheck? {
            guard let accountDataDirectory else { return nil }
            let journal = ExactDuplicateMergeJournalFileStore(accountDataDirectory: accountDataDirectory)
            guard let pending = journal.pendingMerges() else { return PendingMergeCheck(reason: .journalUnreadable) }
            return pending.isEmpty ? nil : PendingMergeCheck(reason: .mergeWaits)
        }
        if let duplicates {
            try await duplicates.excludingMerges {
                guard await duplicates.confirmNoPendingMerges() else { throw blocker() ?? PendingMergeCheck() }
                try await perform()
            }
        } else {
            if let error = blocker() { throw error }
            try await perform()
        }
    }
}
