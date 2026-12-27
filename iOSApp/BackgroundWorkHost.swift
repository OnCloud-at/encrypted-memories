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
    private var ownRequests: [BackgroundWindowKind: UUID] = [:]
    /// The answer of iOS to the registration (true: accepted) and to each request (nil: accepted).
    var onRegistered: (BackgroundWindowKind, Bool) -> Void = { _, _ in }
    var onSubmitted: (BackgroundWindowKind, (any Error)?) -> Void = { _, _ in }

    private init() {}

    /// Runs during app initialization, before iOS can deliver a window.
    func register() {
        BackgroundWorkScheduler.shared.requester = self
        for kind in BackgroundWorkScheduler.requestedKinds {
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
                    self.ownRequests[kind] = nil
                    launched.expirationHandler = BackgroundWorkScheduler.shared.open(kind) {
                        launched.expirationHandler = nil
                        launched.setTaskCompleted(success: $0)
                    }
                }
            }
            if !accepted {
                logger.error("Background task registration failed for \(kind.rawValue, privacy: .public)")
            }
            onRegistered(kind, accepted)
        }
    }

    // MARK: - BackgroundWindowRequesting

    func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?) {
        guard let submitter = submitters[kind] else { return }
        let id = UUID()
        ownRequests[kind] = id
        submitter.submit(
            blocking: { try BGTaskScheduler.shared.submit(Self.request(kind, earliestBegin: earliestBegin)) },
            offMainThread: Self.offMainSubmission(kind, earliestBegin: earliestBegin),
            completion: { [weak self] error in
                BackgroundWorkLog.system.requestSubmitted(
                    kind, earliestBegin: earliestBegin, errorCode: error.map { ($0 as NSError).code })
                if let error {
                    if self?.ownRequests[kind] == id { self?.ownRequests[kind] = nil }
                    self?.logger.error("Background request failed: \(error.localizedDescription, privacy: .public)")
                }
                self?.onSubmitted(kind, error)
            })
    }

    func cancel(_ kind: BackgroundWindowKind) {
        ownRequests[kind] = nil
        submitters[kind]?.cancel()
    }

    func pendingKinds() async -> Set<BackgroundWindowKind>? {
        let before = ownRequests
        let answer = await BackgroundTaskRequestSubmitter.answer {
            await BGTaskScheduler.shared.pendingTaskRequests().map(\.identifier)
        }
        guard let answer else { return Set(ownRequests.keys) }
        return Set(BackgroundWorkScheduler.requestedKinds.filter { answer.contains(Self.identifier(of: $0)) })
            .union(ownRequests.keys.filter { ownRequests[$0] != before[$0] || submitters[$0]?.isSubmitting == true })
    }

    func submissionsEnded(after reconciliation: Task<Void, Never>?) async {
        let all = Array(submitters.values)
        await all.first?.pendingSubmissionsEnded(also: Array(all.dropFirst()), after: reconciliation)
    }

    // MARK: - Requests

    /// The identifiers keep their first names, so that requests of an earlier version stay valid.
    nonisolated static func identifier(of kind: BackgroundWindowKind) -> String {
        switch kind {
        case .photoBackup: "at.oncloud.encryptedmemories.photo-backup.processing"
        case .smartSearch: "at.oncloud.encryptedmemories.smart-search.processing"
        case .libraryRefresh: "at.oncloud.encryptedmemories.photo-backup.refresh"
        case .continuedBackup: PhotoBackupContinuedTask.identifierPrefix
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
