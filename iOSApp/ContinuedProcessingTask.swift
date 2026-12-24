import BackgroundTasks
import Foundation
import PhotoLibraryBackupAdapter
import PhotosCore
import UIKit
import UploadCore

/// The iOS scheduler of one kind of continued processing task: the request, the registration of its launch handler and
/// the system card. The shared submission decides when to submit; the shared session owns the work, the card texts and
/// the one result.
@MainActor
final class ContinuedProcessingTask {
    typealias MakeSession =
        @MainActor (BackgroundWindowCompletion, @escaping @MainActor (ContinuedTaskCard) -> Void)
        -> any ContinuedTaskSession

    /// Every request's identifier starts with its prefix; Info.plist permits `<prefix>*`.
    nonisolated static let photoBackupPrefix = "at.oncloud.encryptedmemories.photo-backup.continued."
    nonisolated static let duplicatesMergePrefix = "at.oncloud.encryptedmemories.duplicates-merge.continued."

    /// The photo backup, after the person chose "Continue" in the continued-backup prompt (#1108).
    static let photoBackup = ContinuedProcessingTask(
        kind: .continuedBackup, identifierPrefix: photoBackupPrefix, title: PhotoLibraryContinuedBackupCard.title,
        subtitle: PhotoLibraryContinuedBackupCard.preparingSubtitle
    ) {
        guard let controller = PhotoLibraryBackupSharedRef.shared.controller else { return nil }
        return { completion, report in
            PhotoLibraryContinuedBackupSession(
                controller: controller, completion: completion,
                endShortGrace: { PhotoBackupBackgroundGrace.shared.end() }, report: report)
        }
    }

    private(set) var submission: ContinuedTaskSubmission!
    private let kind: BackgroundWindowKind
    /// Nil when nothing is there to carry, for example after a sign-out.
    private let session: @MainActor () -> MakeSession?

    init(
        kind: BackgroundWindowKind, identifierPrefix: String, title: String, subtitle: String,
        session: @escaping @MainActor () -> MakeSession?
    ) {
        self.kind = kind
        self.session = session
        submission = ContinuedTaskSubmission(
            kind: kind,
            isSceneActive: { UIApplication.shared.applicationState == .active },
            makeIdentifier: { identifierPrefix + UUID().uuidString },
            register: { [weak self] identifier in
                // Continued processing registrations are exempt from the rule to register before the launch ends.
                BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { @Sendable task in
                    Task { @MainActor in
                        guard let self else { return task.setTaskCompleted(success: false) }
                        self.launch(task, identifier: identifier)
                    }
                }
            },
            blocking: {
                try BGTaskScheduler.shared.submit(Self.request(identifier: $0, title: title, subtitle: subtitle))
            },
            offMainThread: { identifier in
                guard #available(iOS 27.0, *) else { return nil }
                return {
                    try await BGTaskScheduler.shared.submitTaskRequest(
                        Self.request(identifier: identifier, title: title, subtitle: subtitle))
                }
            })
    }

    /// The request for one action of the person: it runs now or fails now, so it never starts later without the person.
    nonisolated private static func request(
        identifier: String, title: String, subtitle: String
    ) -> BGContinuedProcessingTaskRequest {
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = .fail
        request.requiredResources = []
        return request
    }

    private func launch(_ task: BGTask, identifier: String) {
        guard submission.isCurrent(identifier), let task = task as? BGContinuedProcessingTask,
            let makeSession = session()
        else {
            task.setTaskCompleted(success: false)
            submission.taskEnded(identifier)
            return
        }
        let completion = BackgroundWindowCompletion(kind: kind) { [weak self] success in
            task.setTaskCompleted(success: success)
            MainActor.assumeIsolated { self?.submission.taskEnded(identifier) }
        }
        var shown: ContinuedTaskCard?
        let session = makeSession(completion) { card in
            task.progress.totalUnitCount = card.progress.totalUnitCount
            task.progress.completedUnitCount = card.progress.completedUnitCount
            if shown?.title != card.title || shown?.subtitle != card.subtitle {
                task.updateTitle(card.title, subtitle: card.subtitle)
            }
            shown = card
        }
        task.expirationHandler = { @Sendable [kind] in
            BackgroundWorkLog.system.expirationReceived(kind)
            Task { @MainActor in session.expire() }
        }
        Task { await session.run() }
    }
}
