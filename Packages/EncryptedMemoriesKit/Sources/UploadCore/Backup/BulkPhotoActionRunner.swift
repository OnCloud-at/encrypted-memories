import Foundation
import Observation

/// Account-owned admission of an explicitly confirmed, fixed set of photos.
@MainActor
@Observable
public final class BulkPhotoActionRunner {
    public enum Action: Hashable, Sendable { case backUpAgain, keepDeleted, hide, show, restore }

    public struct Confirmation: Equatable, Sendable {
        public let id: UUID
        public let action: Action
        public let items: [BackupFailedItem]
        public internal(set) var scope: BackupProblemSnapshot?
        public var count: Int { scope?.total ?? items.count }
        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    public struct Summary: Equatable, Sendable {
        public let action: Action
        public let total: Int
        public let completed: Int
        public let stayed: Int
        public let cancelled: Bool
    }

    public private(set) var confirmation: Confirmation?
    public private(set) var action: Action?
    public var showsResult: Bool { summary != nil && (action == .restore || (action == .backUpAgain && total > 1)) }
    public private(set) var summary: Summary?
    public private(set) var isRunning = false
    public private(set) var processed = 0
    public private(set) var completed = 0
    public private(set) var total = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var captureTask: Task<BackupProblemSnapshot?, Never>?
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private let sleep: @MainActor (TimeInterval) async throws -> Void

    public convenience init() {
        self.init { try await Task.sleep(for: .seconds($0)) }
    }

    /// `sleep` paces the start of each later photo; tests can hold a run between two photos.
    public init(sleep: @escaping @MainActor (TimeInterval) async throws -> Void) {
        self.sleep = sleep
    }

    /// A snapshot is consent for these rows only. Preparing it never changes a row.
    public func prepare(_ items: [BackupFailedItem], action: Action) -> Confirmation? {
        guard !retired, !isRunning, confirmation == nil, !items.isEmpty else { return nil }
        let selection = BackupProblemPhotoSelection(
            items, decisionIssue: action == .backUpAgain ? .deletedElsewhere : .remoteDeletion)
        let snapshot = Confirmation(id: UUID(), action: action, items: selection.items)
        confirmation = snapshot
        return snapshot
    }

    public func dismissConfirmation() { confirmation = nil }
    public func dismissSummary() {
        guard !isRunning else { return }
        summary = nil
        processed = 0
        completed = 0
        total = 0
    }

    public func prepare(_ scope: BackupProblemSnapshot, action: Action) -> Confirmation? {
        guard !retired, !isRunning, confirmation == nil, scope.total > 0, !scope.causes.isEmpty,
            scope.causes.allSatisfy({ $0.actions.contains(action) })
        else { return nil }
        let request = Confirmation(id: UUID(), action: action, items: [], scope: scope)
        confirmation = request
        return request
    }

    /// Sign-out joins the same off-main read that supplies the visible list and its action scope.
    package func capture(in queue: UploadBackupSyncQueueManifestStore) async -> BackupProblemSnapshot? {
        guard !retired, captureTask == nil else { return nil }
        let capture = Task.detached(priority: .utility) { BackupProblemSnapshot.listed(in: queue) }
        captureTask = capture
        let captured = await withTaskCancellationHandler {
            await capture.value
        } onCancel: {
            capture.cancel()
        }
        captureTask = nil
        return retired || Task.isCancelled ? nil : captured
    }

    /// Call only from the visible confirmation's affirmative action. A successful row means queued or restored,
    /// according to `action`, never that an upload finished. The operation keeps each failed row's reason.
    @discardableResult
    public func start(
        _ confirmation: Confirmation, didChange: @escaping @MainActor () -> Void = {},
        perform: @escaping @MainActor (BackupFailedItem) async -> Bool
    ) -> Bool {
        guard !retired, !isRunning, self.confirmation == confirmation else { return false }
        self.confirmation = nil
        action = confirmation.action
        summary = nil
        isRunning = true
        processed = 0
        completed = 0
        stopRequested = false
        total = confirmation.count
        task = Task {
            if let scope = confirmation.scope, confirmation.action == .hide || confirmation.action == .show {
                while processed < total, !Task.isCancelled, !stopRequested {
                    let range = processed..<min(total, processed + 200)
                    let write = Task.detached {
                        scope.changeNotices(range, hide: confirmation.action == .hide)
                    }
                    guard let changed = await write.value else { break }
                    completed += changed
                    processed = range.upperBound
                }
            } else {
                var cursor: BackupProblemSnapshot.Cursor?
                repeat {
                    guard !Task.isCancelled, !stopRequested else { break }
                    let items: [BackupFailedItem]
                    if let scope = confirmation.scope {
                        let start = cursor
                        guard let page = await Task.detached(operation: { scope.page(after: start) }).value else {
                            break
                        }
                        items = page.rows.map(\.item)
                        cursor = page.next
                    } else {
                        items = confirmation.items
                    }
                    for item in items {
                        guard !Task.isCancelled, !stopRequested else { break }
                        if processed > 0, confirmation.action == .backUpAgain || confirmation.action == .restore {
                            do { try await sleep(0.25) } catch {
                                stopRequested = true
                                break
                            }
                        }
                        guard !Task.isCancelled, !stopRequested else { break }
                        if await perform(item) { completed += 1 }
                        processed += 1
                        await Task.yield()
                    }
                } while cursor != nil
            }
            if completed > 0 { didChange() }
            summary = Summary(
                action: confirmation.action, total: confirmation.count, completed: completed,
                stayed: confirmation.count - completed, cancelled: Task.isCancelled || stopRequested)
            isRunning = false
            task = nil
        }
        return true
    }

    /// Revokes further admission. A row already running reports its actual outcome before the run ends.
    public func cancel() { task?.cancel() }
    public func stopAfterCurrentPhoto() {
        guard isRunning else { return }
        stopRequested = true
    }
    public func waitUntilFinished() async { await task?.value }

    /// Sign-out joins the operation before the account closes its stores and rejects every later start.
    public func shutdown() async {
        retired = true
        confirmation = nil
        let capture = captureTask
        capture?.cancel()
        cancel()
        _ = await capture?.value
        await waitUntilFinished()
    }
}
