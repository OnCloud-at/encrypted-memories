import AppKit
import PhotosCore

/// Opens background windows for the shared scheduler while the app runs, also without a window or behind another app.
/// macOS chooses the moment by energy, heat and CPU load.
@MainActor
final class MacBackgroundWorkHost {
    /// Maintenance wakes for the shared round. The remaining library work runs while the Mac app is open.
    private static let kinds: [(kind: BackgroundWindowKind, identifier: String, quality: QualityOfService)] = [
        (.photoBackup, "at.oncloud.encryptedmemories.photo-backup", .utility),
        (.smartSearch, "at.oncloud.encryptedmemories.smart-search.processing", .background),
    ]
    private var activities: [NSBackgroundActivityScheduler] = []
    private var generation = UUID()

    func start(_ units: [BackgroundWorkUnit]) {
        stop()
        BackgroundWorkScheduler.shared.accountStarted(units)
        let started = generation
        activities = Self.kinds.map { kind, identifier, quality in
            let activity = NSBackgroundActivityScheduler(identifier: identifier)
            activity.interval = BackgroundWorkScheduler.nextWindowDelay
            activity.tolerance = 5 * 60
            activity.repeats = true
            activity.qualityOfService = quality
            activity.schedule { completion in
                Task { @MainActor [weak self] in
                    guard let self, generation == started else { return completion(.finished) }
                    guard BackgroundWorkScheduler.shared.needsWindow(kind) else { return completion(.finished) }
                    let current = activities.first { $0.identifier == identifier }
                    guard current?.shouldDefer == false else { return completion(.deferred) }
                    let assertion = ProcessInfo.processInfo.beginActivity(
                        options: .background, reason: "Backing up and preparing the photo library")
                    let outcome = await BackgroundWorkScheduler.shared.run(kind, endsAfterBackup: kind == .photoBackup)
                    ProcessInfo.processInfo.endActivity(assertion)
                    completion(outcome.reportsSuccess ? .finished : .deferred)
                }
            }
            return activity
        }
    }

    func stop() {
        generation = UUID()
        activities.forEach { $0.invalidate() }
        activities = []
        BackgroundWorkScheduler.shared.stop()
    }
}
