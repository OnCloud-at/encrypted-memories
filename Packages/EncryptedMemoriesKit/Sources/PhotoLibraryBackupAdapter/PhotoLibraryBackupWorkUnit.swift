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
                let next = Date(timeIntervalSinceNow: BackgroundWorkScheduler.nextWindowDelay)
                return [
                    .photoBackup: nextAutomaticAttemptAt ?? .distantPast, .smartSearch: next, .libraryRefresh: next,
                ]
            },
            state: { [weak self] in self?.windowState(isShort: $0 == .libraryRefresh) ?? .idle },
            run: { [weak self] kind in
                guard let self else { return .finished }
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
                    case .scanned, .yielded, .notNeeded: return .finished
                    case .stopped, .failed, .couldNotStart, nil: return .deferred
                    }
                }
                // Without a pass, for example while the service asks for a pause, the queued photos still wait. So do the
                // files that are too large for a window.
                return holdsLargeFiles || attempt.lastRunID == nil && status.hasOutstandingWork ? .deferred : .finished
            },
            endTurn: { [weak self] kind in
                // The running uploads end, so no byte is sent twice for a turn. The scan of a short window stops.
                guard let self, kind != .libraryRefresh else { return false }
                setTurnIsOver(true)
                return true
            })
    }

    /// A continued task carries the backup beside the windows, so their turns do not hold it.
    private func setTurnIsOver(_ isOver: Bool) {
        if backgroundGrant.now != .continuedTask { backgroundGrant.now = isOver ? .turnIsOver : .window }
    }
}
