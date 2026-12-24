import AppKit
import PhotosCore

/// Opens a background window for the shared scheduler while the app runs, also without a window or behind another app.
/// macOS chooses the moment by energy, heat and CPU load.
@MainActor
final class MacBackgroundWorkHost {
    private var activity: NSBackgroundActivityScheduler?

    func start(_ units: [BackgroundWorkUnit]) {
        stop()
        BackgroundWorkScheduler.shared.accountStarted(units)
        let activity = NSBackgroundActivityScheduler(identifier: "at.oncloud.encryptedmemories.photo-backup")
        activity.interval = BackgroundWorkScheduler.nextWindowDelay
        activity.tolerance = 5 * 60
        activity.repeats = true
        activity.qualityOfService = .utility
        activity.schedule { completion in
            Task { @MainActor [weak self] in
                guard self?.activity?.shouldDefer == false else {
                    completion(.deferred)
                    return
                }
                let assertion = ProcessInfo.processInfo.beginActivity(
                    options: .background, reason: "Backing up and preparing the photo library")
                // A Mac window permits every kind of work, like the window that the charger opens on iOS.
                await BackgroundWorkScheduler.shared.run(.smartSearch)
                ProcessInfo.processInfo.endActivity(assertion)
                completion(.finished)
            }
        }
        self.activity = activity
    }

    func stop() {
        activity?.invalidate()
        activity = nil
        BackgroundWorkScheduler.shared.stop()
    }
}
