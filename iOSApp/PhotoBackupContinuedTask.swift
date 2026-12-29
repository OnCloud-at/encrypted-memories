import BackgroundTasks
import Foundation
import PhotoLibraryBackupAdapter
import PhotosCore
import UIKit
import UploadCore

/// The iOS scheduler of the continued backup task (#1108): the request, the registration of its launch handler and the
/// system card. The shared submission decides when to submit; the shared session owns the passes, the goal, the card
/// texts and the one result.
@MainActor
final class PhotoBackupContinuedTask {
    static let shared = PhotoBackupContinuedTask()

    /// Every request's identifier starts with this prefix; Info.plist permits `<prefix>*`.
    nonisolated static let identifierPrefix = "at.oncloud.encryptedmemories.photo-backup.continued."

    private weak var acceptedController: PhotoLibraryBackupController?
    private var submittedRun: (id: String, settlement: AsyncStream<BackupStatus>)?
    private(set) lazy var submission = PhotoLibraryContinuedBackupSubmission(
        isSceneActive: { UIApplication.shared.applicationState == .active },
        makeIdentifier: { Self.identifierPrefix + UUID().uuidString },
        register: { identifier in
            // Continued processing registrations are exempt from the rule to register before the launch ends.
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { @Sendable task in
                Task { @MainActor in PhotoBackupContinuedTask.shared.launch(task, identifier: identifier) }
            }
        },
        blocking: { try BGTaskScheduler.shared.submit(Self.request(identifier: $0)) },
        offMainThread: { identifier in
            guard #available(iOS 27.0, *) else { return nil }
            return { try await BGTaskScheduler.shared.submitTaskRequest(Self.request(identifier: identifier)) }
        },
        onSlotReleased: { [weak self] in
            guard let self, let releasedRunID = submittedRun?.id else { return }
            submittedRun = nil
            acceptedController = nil
            PhotoBackupBackgroundCoordinator.shared.reconsiderContinuedBackup(excluding: releasedRunID)
        })

    private init() {}

    func consider(controller: PhotoLibraryBackupController) {
        guard let runID = controller.continuationRunID else { return }
        submission.consider(runID: runID) {
            acceptedController = controller
            submittedRun = (runID, controller.runSettlement(runID))
        }
    }

    /// Ask for an immediate window to carry the active backup.
    nonisolated static func request(identifier: String) -> BGContinuedProcessingTaskRequest {
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier, title: PhotoLibraryContinuedBackupCard.title,
            subtitle: PhotoLibraryContinuedBackupCard.preparingSubtitle)
        request.strategy = .fail
        request.requiredResources = []
        return request
    }

    private func launch(_ task: BGTask, identifier: String) {
        guard submission.isCurrent(identifier), let task = task as? BGContinuedProcessingTask,
            let controller = acceptedController, PhotoLibraryBackupSharedRef.shared.controller === controller,
            let submittedRun
        else {
            task.setTaskCompleted(success: false)
            submission.taskEnded(identifier)
            return
        }
        BackgroundWorkLog.system.notice(.photoBackup, "continued.launched")
        let completion = BackgroundWindowCompletion(kind: .continuedBackup) { [weak self] success in
            task.setTaskCompleted(success: success)
            MainActor.assumeIsolated { self?.submission.taskEnded(identifier) }
        }
        var shown: PhotoLibraryContinuedBackupSession.Card?
        let session = PhotoLibraryContinuedBackupSession(
            controller: controller, submittedRunID: submittedRun.id, submittedOutcome: submittedRun.settlement,
            completion: completion,
            endShortGrace: { PhotoBackupBackgroundGrace.shared.end() },
            report: { card in
                task.progress.totalUnitCount = card.progress.totalUnitCount
                task.progress.completedUnitCount = card.progress.completedUnitCount
                if shown?.title != card.title || shown?.subtitle != card.subtitle {
                    task.updateTitle(card.title, subtitle: card.subtitle)
                }
                shown = card
            })
        let recordExpiration = submission.expirationHandler(for: identifier)
        task.expirationHandler = { @Sendable in
            recordExpiration()
            BackgroundWorkLog.system.expirationReceived(.continuedBackup)
            Task { @MainActor in session.expire() }
        }
        Task { await session.run() }
    }
}
