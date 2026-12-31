import AppKit
import Observation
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
    private var activities: [BackgroundWindowKind: (id: UUID, scheduler: NSBackgroundActivityScheduler)] = [:]
    private var generation = UUID()

    func start(_ units: [BackgroundWorkUnit]) {
        stop()
        BackgroundWorkScheduler.shared.accountStarted(units)
        trackDemand()
    }

    private func trackDemand() {
        let started = generation
        withObservationTracking {
            updateActivities()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == started else { return }
                self.trackDemand()
            }
        }
    }

    private func updateActivities() {
        for (kind, identifier, quality) in Self.kinds {
            if !BackgroundWorkScheduler.shared.needsWindow(kind) {
                activities.removeValue(forKey: kind)?.scheduler.invalidate()
            } else if activities[kind] == nil {
                schedule(kind, identifier: identifier, quality: quality)
            }
        }
    }

    private func schedule(_ kind: BackgroundWindowKind, identifier: String, quality: QualityOfService) {
        let activity = NSBackgroundActivityScheduler(identifier: identifier)
        let id = UUID()
        activity.interval = BackgroundWorkScheduler.nextWindowDelay
        activity.tolerance = 5 * 60
        activity.repeats = true
        activity.qualityOfService = quality
        activities[kind] = (id, activity)
        activity.schedule { completion in
            Task { @MainActor [weak self] in
                guard let self, let current = activities[kind], current.id == id else {
                    return completion(.finished)
                }
                guard BackgroundWorkScheduler.shared.needsWindow(kind) else {
                    completion(.finished)
                    return updateActivities()
                }
                guard !current.scheduler.shouldDefer else { return completion(.deferred) }
                let assertion = ProcessInfo.processInfo.beginActivity(
                    options: .background, reason: "Backing up and preparing the photo library")
                let outcome = await BackgroundWorkScheduler.shared.run(kind, endsAfterBackup: kind == .photoBackup)
                ProcessInfo.processInfo.endActivity(assertion)
                completion(outcome.reportsSuccess ? .finished : .deferred)
                if activities[kind]?.id == id { updateActivities() }
            }
        }
    }

    func stop() {
        generation = UUID()
        activities.values.forEach { $0.scheduler.invalidate() }
        activities = [:]
        BackgroundWorkScheduler.shared.stop()
    }
}
