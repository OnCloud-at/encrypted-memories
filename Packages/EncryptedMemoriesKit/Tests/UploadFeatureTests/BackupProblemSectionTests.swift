import Foundation
import PhotosCore
import Testing
import UploadCore
import UploadFeature

@Suite
struct BackupProblemSectionTests {
    @Test func sectionsKeepTheirOrderAndTheOriginalRows() {
        let permanent = item("permanent", issue: .unsupported)
        let waiting = item("waiting", issue: .network)
        let decision = item("decision", issue: .deletedElsewhere)
        let action = item("action", issue: .accountStorage)
        let items = [permanent, waiting, decision, action]

        let sections = BackupProblemSection.grouped(items, section: { $0.category.section })

        #expect(sections.map(\.id) == [.actionNeeded, .continuesByItself, .notPossible])
        #expect(sections.map(\.items) == [[decision, action], [waiting], [permanent]])
        #expect(
            sections.map(\.title)
                == [BackupIssueSection.actionNeeded, .continuesByItself, .notPossible].map(\.localizedTitle))
        #expect(items.offersUserRetry)
    }

    /// A stored deletion decision is a calm choice in its own section, never "Action needed" (#1706).
    @Test func aStoredDeletionDecisionHasItsOwnCalmSection() {
        let decision = BackupFailedItem(
            entry: UploadBackupSyncQueueEntry(
                source: .init(kind: .photoLibraryAsset, identifier: "deleted"), revision: .init(rawValue: 1),
                originalFilename: "deleted.heic", state: .failedPermanent,
                lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "").persistedValue, updatedAt: Date()))
        let sections = BackupProblemSection.grouped([decision], item: { $0 })
        #expect(sections.map(\.id) == [.deletedInProton])
        #expect(sections.first?.title == L10n.string("backup.section_deleted_in_proton"))
    }

    /// A failed row without a cause the person can fix keeps the category that Try again selects, but its section is
    /// "Continues by itself", because the next launch runs it again.
    @Test func aFailedRowGroupsByItsOutcomeSection() {
        let failed = BackupFailedItem(
            entry: UploadBackupSyncQueueEntry(
                source: .init(kind: .photoLibraryAsset, identifier: "failed"), revision: .init(rawValue: 1),
                originalFilename: "failed.heic", state: .failed,
                lastError: BackupIssueRecord(kind: .remoteService, detail: "").persistedValue, updatedAt: Date()))
        #expect(failed.category == .userResolvable)
        #expect(failed.section == .continuesByItself)
        let sections = BackupProblemSection.grouped([failed], item: { $0 })
        #expect(sections.map(\.id) == [.continuesByItself])
    }

    @Test func noRowsGiveNoSections() {
        let items: [BackupFailedItem] = []
        #expect(BackupProblemSection.grouped(items, section: { $0.category.section }).isEmpty)
        #expect(!items.offersUserRetry)
    }

    private func item(_ id: String, issue: BackupIssueKind) -> BackupFailedItem {
        BackupFailedItem(
            id: id, filename: "\(id).heic", reason: "Localized reason", isPermanent: false,
            issue: issue, nextAttemptAt: .distantFuture)
    }
}
