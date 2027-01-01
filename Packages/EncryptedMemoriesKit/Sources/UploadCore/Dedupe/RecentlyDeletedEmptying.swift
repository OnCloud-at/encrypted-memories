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
        case checking, confirm
        case failed(PendingMergeCheck.Reason)

        public static func prepare(
            includesProtonTrash: Bool, checkingMergesWith duplicates: (any ExactDuplicateMerging)?,
            accountDataDirectory: URL?
        ) async -> Self {
            guard includesProtonTrash else { return .confirm }
            // Recovery may clear the only record needed if the kept copy disappears before confirmation.
            if let error = await blocker(duplicates, accountDataDirectory) { return .failed(error.reason) }
            return .confirm
        }

        public static func failure(_ error: any Error) -> Self {
            .failed((error as? PendingMergeCheck)?.reason ?? .unknown)
        }
    }

    public static func empty(
        _ trash: any TrashProvider, checkingMergesWith duplicates: (any ExactDuplicateMerging)?,
        accountDataDirectory: URL?, beforeEmpty: @MainActor () async throws -> Void = {}
    ) async throws {
        func perform() async throws {
            try Task.checkCancellation()
            try await beforeEmpty()
            try Task.checkCancellation()
            try await trash.emptyTrash()
        }

        // Recheck under exclusion and hold it through both removals. Account recovery can also run after a refusal.
        if let duplicates {
            try await duplicates.excludingMerges {
                guard await duplicates.confirmNoPendingMerges() else {
                    throw await blocker(duplicates, accountDataDirectory) ?? PendingMergeCheck()
                }
                try await perform()
            }
        } else {
            if let error = await blocker(nil, accountDataDirectory) { throw error }
            try await perform()
        }
    }

    private static func blocker(
        _ duplicates: (any ExactDuplicateMerging)?, _ directory: URL?
    ) async -> PendingMergeCheck? {
        let count: Int?
        if let duplicates {
            count = await duplicates.pendingMergeCount()
        } else if let directory {
            count = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory).pendingMerges()?.count
        } else {
            return PendingMergeCheck()
        }
        guard let count else { return PendingMergeCheck(reason: .journalUnreadable) }
        return count == 0 ? nil : PendingMergeCheck(reason: .mergeWaits)
    }
}
