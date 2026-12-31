import PhotoLibraryBackupAdapter
import PhotosCore
import UploadCore

/// Binds the continued backup request to the account, run and settlement accepted at submission.
@MainActor
final class PhotoBackupContinuedTask {
    static let shared = PhotoBackupContinuedTask()

    /// Every request's identifier starts with this prefix; Info.plist permits the same prefix followed by a wildcard.
    nonisolated static let identifierPrefix = "at.oncloud.encryptedmemories.photo-backup.continued."

    private weak var acceptedController: PhotoLibraryBackupController?
    private var submittedRun: (id: String, settlement: AsyncStream<BackupStatus>)?
    private lazy var task = ContinuedProcessingTask(
        kind: .continuedBackup,
        identifierPrefix: Self.identifierPrefix,
        title: PhotoLibraryContinuedBackupCard.title,
        subtitle: PhotoLibraryContinuedBackupCard.preparingSubtitle,
        onSlotReleased: { [weak self] in self?.releaseRun() },
        session: { [weak self] in
            guard let self, let controller = acceptedController,
                PhotoBackupBackgroundCoordinator.shared.controller === controller, let submittedRun
            else { return nil }
            BackgroundWorkLog.system.notice(.photoBackup, "continued.launched")
            return { completion, report in
                PhotoLibraryContinuedBackupSession(
                    controller: controller, submittedRunID: submittedRun.id, submittedOutcome: submittedRun.settlement,
                    completion: completion,
                    endShortGrace: { PhotoBackupBackgroundGrace.shared.end() },
                    report: report)
            }
        })

    var submission: ContinuedTaskSubmission { task.submission }

    private init() {}

    func consider(controller: PhotoLibraryBackupController) {
        guard let runID = controller.continuationRunID else { return }
        submission.consider(runID: runID) {
            acceptedController = controller
            submittedRun = (runID, controller.runSettlement(runID))
        }
    }

    private func releaseRun() {
        guard let releasedRunID = submittedRun?.id else { return }
        submittedRun = nil
        acceptedController = nil
        PhotoBackupBackgroundCoordinator.shared.reconsiderContinuedBackup(excluding: releasedRunID)
    }
}
