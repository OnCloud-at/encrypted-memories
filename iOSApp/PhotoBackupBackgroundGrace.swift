import PhotoLibraryBackupAdapter
import PhotosCore
import UIKit

/// Protects an active foreground pass with the short system grace window if the app backgrounds.
/// It never owns backup state: the shared controller keeps every transition durable.
@MainActor
final class PhotoBackupBackgroundGrace {
    static let shared = PhotoBackupBackgroundGrace()

    private let protection: BackgroundBackupRunProtection
    private let grace: BackgroundGrace

    init(protection: BackgroundBackupRunProtection = .shared, grace: BackgroundGrace? = nil) {
        self.protection = protection
        self.grace = grace ?? BackgroundGrace(name: "Photo backup")
    }

    /// Acquire the assertion while the pass is foreground-active. Waiting for `scenePhase == .background`
    /// can be too late for the system to grant it.
    func protectActiveRun(controller: PhotoLibraryBackupController) {
        guard let runID = controller.activeExecutionRunID else { return }
        // A processing window carries this run; the short grace would only hold the app past the window's own end.
        guard !protection.isProtected(owner: controller, runID: runID) else { return }
        grace.begin { [protection, weak controller] in
            let isProtected = controller.map { protection.isProtected(owner: $0, runID: runID) } ?? false
            BackgroundWorkLog.system.notice(
                .photoBackup, "grace.expired",
                [
                    (.init("protected"), .flag(isProtected)),
                    (.init("stopsItsPass"), .flag(controller != nil && !isProtected)),
                ])
            if let controller, !isProtected { controller.stopSync(runID: runID) }
        }
    }

    func end() { grace.end() }
}
