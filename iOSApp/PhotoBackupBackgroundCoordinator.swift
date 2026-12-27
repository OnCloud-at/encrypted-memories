import BackgroundTasks
import Observation
import PhotoLibraryBackupAdapter
import PhotosCore
import UIKit
import UploadCore

/// The iOS side of the photo backup that is not a window: the short grace of a running pass, the display that stays
/// awake, and the message when iOS refuses background work.
@MainActor
final class PhotoBackupBackgroundCoordinator {
    static let shared = PhotoBackupBackgroundCoordinator()

    /// The backup of the current account. It outlives every scene; a sign-out releases it.
    private(set) weak var controller: PhotoLibraryBackupController?
    private var registrationIssue: BackupExecutionOpportunityIssue?
    private var requestIssue: BackupExecutionOpportunityIssue?
    private var applicationIsForegroundActive = false
    private var backupIsActivelyProcessing = false
    private var continuedBackupObserver: Task<Void, Never>?

    private init() {
        BackgroundWorkHost.shared.onRegistered = { [weak self] kind, accepted in
            guard kind == .photoBackup else { return }
            self?.registrationIssue = accepted ? nil : .registrationFailed
            self?.publishExecutionIssue()
        }
        BackgroundWorkHost.shared.onSubmitted = { [weak self] kind, error in
            guard kind == .photoBackup else { return }
            self?.requestIssue = error.map(Self.executionIssue)
            self?.publishExecutionIssue()
        }
    }

    /// Connects the account's backup to iOS. No backup behavior is implemented here; the hook only protects a running
    /// pass from suspension.
    func configure(controller: PhotoLibraryBackupController) {
        self.controller = controller
        publishExecutionIssue()
        applicationIsForegroundActive = UIApplication.shared.applicationState == .active
        continuedBackupObserver?.cancel()
        observeContinuedBackup(controller)
        controller.idleTimerHook = { [weak controller] isBackingUp in
            Self.shared.backupIsActivelyProcessing = isBackingUp
            Self.shared.updateIdleTimer()
            if isBackingUp, let controller {
                PhotoBackupBackgroundGrace.shared.protectActiveRun(controller: controller)
            } else {
                PhotoBackupBackgroundGrace.shared.end()
            }
        }
    }

    func detach() {
        continuedBackupObserver?.cancel()
        continuedBackupObserver = nil
        PhotoBackupBackgroundGrace.shared.end()
        requestIssue = nil
        publishExecutionIssue()
        controller = nil
        backupIsActivelyProcessing = false
        updateIdleTimer()
    }

    func applicationDidEnterBackground() {
        applicationIsForegroundActive = false
        updateIdleTimer()
    }

    /// The foreground needs no window. A refused request is no failed backup while the backup runs on screen.
    func applicationDidBecomeActive() {
        if !applicationIsForegroundActive { PhotoBackupContinuedTask.shared.submission.foregroundDidResume() }
        applicationIsForegroundActive = true
        updateIdleTimer()
        requestIssue = nil
        publishExecutionIssue()
        controller?.applicationDidBecomeActive()
        if let controller { considerContinuedBackup(controller) }
    }

    func displayPreferenceDidChange() {
        updateIdleTimer()
    }

    private func observeContinuedBackup(_ controller: PhotoLibraryBackupController) {
        let initialRequest = controller.requestsBackgroundBackup
        continuedBackupObserver = Task { [weak self] in
            var previous: String?
            var requested = initialRequest
            for await (runID, needsWindow) in Observations({
                (controller.continuationRunID, controller.requestsBackgroundBackup)
            }) {
                guard !Task.isCancelled, let self, self.controller === controller else { return }
                if requested != needsWindow {
                    requested = needsWindow
                    BackgroundWorkScheduler.shared.requestWindows()
                }
                guard previous != runID else { continue }
                previous = runID
                considerContinuedBackup(controller)
            }
        }
    }

    private func considerContinuedBackup(_ controller: PhotoLibraryBackupController) {
        if applicationIsForegroundActive { PhotoBackupContinuedTask.shared.consider(controller: controller) }
    }

    func reconsiderContinuedBackup(excluding runID: String) {
        guard let controller, controller.continuationRunID != runID else { return }
        considerContinuedBackup(controller)
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = BackupDisplayWakePolicy.shouldKeepDisplayAwake(
            userOptedIn: UserDefaults.standard.bool(
                forKey: AppSettingsKey.keepDisplayAwakeDuringForegroundBackup
            ),
            applicationIsForegroundActive: applicationIsForegroundActive,
            backupIsActivelyProcessing: backupIsActivelyProcessing
        )
    }

    private func publishExecutionIssue() {
        controller?.setExecutionOpportunityIssue(registrationIssue ?? requestIssue)
    }

    private static func executionIssue(for error: any Error) -> BackupExecutionOpportunityIssue {
        let error = error as NSError
        guard error.domain == BGTaskScheduler.errorDomain,
            let code = BGTaskScheduler.Error.Code(rawValue: error.code)
        else { return .unknown }
        switch code {
        case .unavailable: return .backgroundRefreshUnavailable
        case .notPermitted: return .backgroundLaunchNotPermitted
        case .tooManyPendingTaskRequests: return .schedulerCapacity
        case .immediateRunIneligible: return .immediateRunIneligible
        @unknown default: return .unknown
        }
    }
}
