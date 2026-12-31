import BackgroundTasks
import Foundation
import PhotosCore
import os

/// Connects the shared scheduler to the background tasks of iOS. The scheduler decides what runs in a window and which
/// windows it needs; this host only registers, requests and delivers them.
@MainActor
final class BackgroundWorkHost: BackgroundWindowRequesting {
    static let shared = BackgroundWorkHost()

    private let logger = Logger(subsystem: "at.oncloud.encryptedmemories", category: "BackgroundWork")
    private var submitters: [BackgroundWindowKind: BackgroundTaskRequestSubmitter] = [:]
    private init() {}

    /// Runs during app initialization, before iOS can deliver a window.
    func register() {
        BackgroundWorkScheduler.shared.requester = self
        for kind in BackgroundWorkScheduler.requestedKinds { _ = register(kind) }
    }

    func register(_ kind: BackgroundWindowKind, beforeOpening: @escaping @MainActor () -> Void = {}) -> Bool {
        submitters[kind] = BackgroundTaskRequestSubmitter(
            cancelRequest: {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier(of: kind))
            },
            onErrorAfterCancel: { [logger] error in
                logger.error("A cancelled request failed: \(error.localizedDescription, privacy: .public)")
            })
        // iOS runs the launch handler on a queue that it chooses.
        let accepted = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.identifier(of: kind), using: nil
        ) { @Sendable task in
            // BGTask is not Sendable. The hop relies on its atomic properties and on setTaskCompleted.
            nonisolated(unsafe) let launched = task
            Task { @MainActor in
                beforeOpening()
                launched.expirationHandler = BackgroundWorkScheduler.shared.open(kind) {
                    launched.expirationHandler = nil
                    launched.setTaskCompleted(success: $0)
                }
            }
        }
        if !accepted {
            logger.error("Background task registration failed for \(kind.rawValue, privacy: .public)")
        }
        return accepted
    }

    // MARK: - BackgroundWindowRequesting

    func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?) {
        submit(kind, earliestBegin: earliestBegin) { _ in }
    }

    func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?, report: @escaping @MainActor (Error?) -> Void) {
        submitters[kind]?.submit(
            blocking: { try BGTaskScheduler.shared.submit(Self.request(kind, earliestBegin: earliestBegin)) },
            offMainThread: Self.offMainSubmission(kind, earliestBegin: earliestBegin),
            completion: { [weak self] error in
                BackgroundWorkLog.system.requestSubmitted(
                    kind, earliestBegin: earliestBegin, errorCode: error.map { ($0 as NSError).code })
                if let error {
                    self?.logger.error("Background request failed: \(error.localizedDescription, privacy: .public)")
                }
                report(error)
            })
    }

    func cancel(_ kind: BackgroundWindowKind) { submitters[kind]?.cancel() }

    func backupEnded(_ kind: BackgroundWindowKind, outcome: BackgroundWindowOutcome) async {
        await PhotoBackupBackgroundCoordinator.shared.backupEnded(kind, outcome: outcome)
        _ = await submitters[.photoBackup]?.pendingSubmissionsEnded()
    }

    func submissionsEnded(outcome: BackgroundWindowOutcome) async {
        if outcome == .noAccount { PhotoBackupBackgroundCoordinator.shared.noAccount() }
        let all = Array(submitters.values)
        await all.first?.pendingSubmissionsEnded(also: Array(all.dropFirst()))
    }

    // MARK: - Requests

    /// The identifiers keep their first names, so that requests of an earlier version stay valid.
    nonisolated static func identifier(of kind: BackgroundWindowKind) -> String {
        switch kind {
        case .photoBackup: PhotoBackupBackgroundCoordinator.processingTaskIdentifier
        case .smartSearch: "at.oncloud.encryptedmemories.smart-search.processing"
        case .libraryRefresh: "at.oncloud.encryptedmemories.photo-backup.refresh"
        case .continuedBackup: PhotoBackupContinuedTask.identifierPrefix
        case .duplicatesMerge: ContinuedProcessingTask.duplicatesMergePrefix
        }
    }

    /// The three windows of iOS: a long one with a network, a long one on the charger, and a short one.
    nonisolated static func request(_ kind: BackgroundWindowKind, earliestBegin: Date?) -> BGTaskRequest {
        let request: BGTaskRequest
        if kind == .libraryRefresh {
            request = BGAppRefreshTaskRequest(identifier: identifier(of: kind))
        } else {
            let processing = BGProcessingTaskRequest(identifier: identifier(of: kind))
            processing.requiresNetworkConnectivity = kind == .photoBackup
            processing.requiresExternalPower = kind == .smartSearch
            request = processing
        }
        request.earliestBeginDate = earliestBegin
        return request
    }

    /// The iOS 27 call, which must not run on the main thread; nil before iOS 27.
    nonisolated private static func offMainSubmission(
        _ kind: BackgroundWindowKind, earliestBegin: Date?
    ) -> (@Sendable () async throws -> Void)? {
        guard #available(iOS 27.0, *) else { return nil }
        return { try await BGTaskScheduler.shared.submitTaskRequest(request(kind, earliestBegin: earliestBegin)) }
    }
}
