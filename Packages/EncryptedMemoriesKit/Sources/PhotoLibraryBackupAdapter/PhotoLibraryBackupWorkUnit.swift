import Foundation
import PhotosCore
import UploadCore

extension PhotoLibraryBackupController {
    /// The backup's share of a background window. A long window runs a backup pass. The short window, about 30 seconds
    /// on iOS, only scans the photo library, so that the next long window starts with a ready queue; it uploads nothing.
    public func backgroundWorkUnit(
        owner: BackupExecutionOwner, endShortGrace: @escaping @MainActor () -> Void = {}
    ) -> BackgroundWorkUnit {
        BackgroundWorkUnit(
            .backup, needsLibrary: false,
            requests: { [weak self] in
                guard let self, isEnabled, !isUserPaused else { return [:] }
                return [
                    .photoBackup: nextAutomaticAttemptAt ?? .distantPast,
                    .libraryRefresh: Date(timeIntervalSinceNow: BackgroundWorkScheduler.nextWindowDelay),
                ]
            },
            state: { [weak self] in self?.windowState(isShort: $0 == .libraryRefresh) ?? .idle },
            run: { [weak self] kind in
                guard let self else { return .deferred }
                if kind != .libraryRefresh { setTurnIsOver(false) }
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
                if kind == .libraryRefresh {
                    switch attempt.scanEnd {
                    case .scanned: return .finished
                    case .failed: return .failed
                    case .stopped, .yielded, .notNeeded, .couldNotStart, nil: return .deferred
                    }
                }
                return attempt.passEnd
            },
            endTurn: { [weak self] kind in
                // The running uploads end, so no byte is sent twice for a turn. The scan of a short window stops.
                guard let self else { return false }
                if kind == .libraryRefresh { return yieldRefreshScan() }
                setTurnIsOver(true)
                return true
            })
    }
}
