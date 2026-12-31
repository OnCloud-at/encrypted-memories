import Foundation
import Photos
import PhotosCore
import Testing

@testable import EncryptedMemoriesMobile
@testable import PhotoLibraryBackupAdapter
@testable import UploadFeature

/// The pending-processing-request check that a refresh window runs before it submits a long-window request. The
/// scheduler double replaces the real `BGTaskScheduler`, which answers on no simulator, and the limit of the
/// answer wait is injected, so no test waits five real seconds.
@MainActor @Suite(.serialized) struct MobileProcessingRequestCheckTests {
    /// Answers on the main actor, where the tests read the counts; a scheduler that never answers holds its answer
    /// until the test releases it, like a real scheduler that stays silent.
    @MainActor private final class Scheduler {
        /// The pending identifiers that the scheduler reports; nil reports none.
        private let pending: [String]?
        private var heldAnswer: CheckedContinuation<[String], Never>?
        private(set) var queryCount = 0
        private(set) var submittedCount = 0

        init(pending: [String]?) { self.pending = pending }

        func identifiers() async -> [String] {
            queryCount += 1
            guard let pending else { return await withCheckedContinuation { heldAnswer = $0 } }
            return pending
        }

        func submit() { submittedCount += 1 }

        func releaseHeldAnswer() {
            heldAnswer?.resume(returning: [])
            heldAnswer = nil
        }
    }

    private func makeCheck(_ scheduler: Scheduler) -> PhotoBackupProcessingRequestCheck {
        PhotoBackupProcessingRequestCheck(
            identifier: PhotoBackupBackgroundCoordinator.processingTaskIdentifier,
            pendingIdentifiers: { await scheduler.identifiers() },
            submit: { scheduler.submit() })
    }

    @Test func reenablingPhotosBackupSchedulesProcessingWhenTheAppLeaves() async throws {
        let suite = "backup-consent-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = PhotoLibraryBackupController.Configuration(
            accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults,
            runtimeSignals: .init(current: { .unconstrained }, updates: { AsyncStream { $0.finish() } }))
        configuration.currentAccessState = { .full }
        configuration.requestAccess = { .full }
        // Match the stubbed authorization with an isolated Photos change observer.
        configuration.makeChangeMonitor = { url in
            let operations = PhotoLibraryChangeMonitor.Operations(
                fetch: { PHFetchResult<PHAsset>() }, register: { _ in }, unregister: { _ in })
            return PhotoLibraryChangeMonitor(tokenURL: url, operations: operations)
        }
        let backend = StalledUploadBackend(canUpload: true)
        let controller = PhotoLibraryBackupController(
            configuration: configuration, identityResolver: backend, uploader: backend)
        controller.setEnabledForTesting()
        controller.replaceScanForTesting {}
        let coordinator = PhotoBackupBackgroundCoordinator.shared
        var processingRequests = 0
        coordinator.submitProcessingForTesting = { processingRequests += 1 }
        defer {
            coordinator.detach()
            coordinator.submitProcessingForTesting = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        coordinator.configure(controller: controller)
        let isAvailable = controller.isAvailable
        #expect(isAvailable)
        let toggle = MobileBackupScreen.photosBackupToggle(controller: controller, isAvailable: isAvailable)
        toggle.disableBackup()
        #expect(!controller.isEnabled)
        await toggle.enableBackup()
        #expect(controller.isEnabled)
        let earlierRequests = processingRequests
        coordinator.applicationDidEnterBackground()
        #expect(processingRequests == earlierRequests + 1)
        await controller.shutdown()
    }

    @Test func aPendingRequestStaysAndNothingNewIsSubmitted() async {
        let scheduler = Scheduler(pending: [PhotoBackupBackgroundCoordinator.processingTaskIdentifier])
        await makeCheck(scheduler).workEnded(.libraryRefresh, outcome: .ran)

        #expect(scheduler.queryCount == 1, "the scheduler was asked once for its pending requests")
        #expect(scheduler.submittedCount == 0, "the existing request stays and nothing new is submitted")
    }

    @Test func withoutAPendingRequestExactlyOneRequestIsSubmitted() async {
        // The refresh request is no processing request, so it does not count as pending.
        for pending in [[], [BackgroundWorkHost.identifier(of: .libraryRefresh)]] {
            let scheduler = Scheduler(pending: pending)
            await makeCheck(scheduler).workEnded(.libraryRefresh, outcome: .ran)

            #expect(scheduler.queryCount == 1, "the scheduler was asked once for its pending requests")
            #expect(scheduler.submittedCount == 1, "one new request is submitted")
        }
    }

    /// The answer wait ends at its injected limit, so the test does not sleep the real five seconds.
    @Test func aSchedulerThatDoesNotAnswerInTimeStillGetsARequest() async {
        let scheduler = Scheduler(pending: nil)
        let check = PhotoBackupProcessingRequestCheck(
            identifier: PhotoBackupBackgroundCoordinator.processingTaskIdentifier,
            pendingIdentifiers: { await scheduler.identifiers() },
            answerDeadline: {},
            submit: { scheduler.submit() })
        defer { scheduler.releaseHeldAnswer() }

        await check.workEnded(.libraryRefresh, outcome: .ran)

        #expect(scheduler.submittedCount == 1, "the limit ended the wait, so a request is submitted anyway")
    }
}
