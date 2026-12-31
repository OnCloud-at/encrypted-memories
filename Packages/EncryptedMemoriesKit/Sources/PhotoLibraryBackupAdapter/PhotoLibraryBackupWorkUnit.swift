import Foundation
import PhotosCore
import UploadCore

extension PhotoLibraryBackupController {
    public var requestsBackgroundBackup: Bool { isEnabled && !isUserPaused }

    /// The backup's share of a background window. A long window runs a backup pass. The short window, about 30 seconds
    /// on iOS, only scans the photo library, so that the next long window starts with a ready queue; it uploads nothing.
    public func backgroundWorkUnit(
        owner: BackupExecutionOwner, endShortGrace: @escaping @MainActor () -> Void = {}
    ) -> BackgroundWorkUnit {
        BackgroundWorkUnit(
            .backup, needsLibrary: false,
            requests: { [weak self] in
                guard let self, requestsBackgroundBackup else { return [:] }
                return [
                    .photoBackup: nextAutomaticAttemptAt ?? .distantPast,
                    .libraryRefresh: .distantPast,
                ]
            },
            state: { [weak self] in self?.windowState(isShort: $0 == .libraryRefresh) ?? .idle },
            run: { [weak self] kind in
                guard let self else { return .notNeeded }
                let attempt = PhotoLibraryBackupWindowAttempt(owner: owner, endShortGrace: endShortGrace)
                let work = Task {
                    if kind == .libraryRefresh {
                        await attempt.scan(controller: self)
                    } else {
                        await attempt.run(controller: self)
                    }
                }
                attempt.work = work
                // The attempt cancels its own work, after it marked the end and before it stops the run it carries.
                await withTaskCancellationHandler {
                    await work.value
                } onCancel: {
                    Task { @MainActor in attempt.expire() }
                }
                return attempt.result
            })
    }
}
