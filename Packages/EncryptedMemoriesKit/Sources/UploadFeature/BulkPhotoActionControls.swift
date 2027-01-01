import DesignSystemCore
import PhotosCore
import SwiftUI
import UploadCore

/// One fixed area for consent, progress and the acknowledged result. Closing its host never cancels a run.
public struct BulkPhotoActionControls: View {
    private let runner: BulkPhotoActionRunner
    private let count: Int
    private let availability: @MainActor () -> Bool
    private let ownsActivity: @MainActor () -> Bool
    private let prepare: @MainActor () async -> BulkPhotoActionRunner.Confirmation?
    private let start: @MainActor (BulkPhotoActionRunner.Confirmation) -> Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isPreparing = false
    @State private var pending: BulkPhotoActionRunner.Confirmation?
    @State private var showsConfirmation = false

    public init(
        runner: BulkPhotoActionRunner, count: Int,
        isAvailable: @escaping @MainActor () -> Bool,
        ownsActivity: @escaping @MainActor () -> Bool = { true },
        prepare: @escaping @MainActor () async -> BulkPhotoActionRunner.Confirmation?,
        start: @escaping @MainActor (BulkPhotoActionRunner.Confirmation) -> Bool
    ) {
        self.runner = runner
        self.count = count
        availability = isAvailable
        self.ownsActivity = ownsActivity
        self.prepare = prepare
        self.start = start
    }

    public var body: some View {
        VStack(spacing: 0) {
            if ownsActivity(), runner.isRunning || runner.showsResult {
                BulkPhotoActivity(runner: runner)
            } else if isAvailable, count > 0, !isPreparing, !runner.isRunning {
                let layout =
                    dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    Text(
                        count == 1
                            ? L10n.string("backup.bulk_count_one \(count.formatted())")
                            : L10n.string("backup.bulk_count_other \(count.formatted())")
                    )
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("backup.bulk.count")
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    Button(actionTitle) { isPreparing = true }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("backup.bulk.backUpAgain")
                }
                .padding()
                .background(.bar)
            }
        }
        .alert(confirmationTitle, isPresented: $showsConfirmation, presenting: pending) { confirmation in
            Button(confirmTitle) {
                _ = start(confirmation)
                pending = nil
            }
            .accessibilityIdentifier("backup.bulk.confirm")
            Button(L10n.string("action.cancel"), role: .cancel) { clearConfirmation() }
        } message: { _ in
            Text(confirmationMessage)
        }
        .onChange(of: showsConfirmation) { _, visible in
            if !visible { clearConfirmation() }
        }
        .onChange(of: runner.confirmation?.id) { _, id in
            if id == nil { showsConfirmation = false }
        }
        .onChange(of: isAvailable) { _, available in
            if !available {
                isPreparing = false
                clearConfirmation()
            }
        }
        .onDisappear {
            isPreparing = false
            clearConfirmation()
        }
        .task(id: isPreparing) {
            guard isPreparing, isAvailable else { return }
            let confirmation = await prepare()
            guard !Task.isCancelled else { return }
            isPreparing = false
            guard isAvailable else {
                clearConfirmation()
                return
            }
            if let confirmation {
                pending = confirmation
                showsConfirmation = true
            }
        }
    }

    private var isAvailable: Bool { availability() }

    private var confirmationTitle: String {
        let total = pending?.count ?? 0
        return total == 1
            ? L10n.string("albumsync.bulk_title_one \(total.formatted())")
            : L10n.string("albumsync.bulk_title_other \(total.formatted())")
    }

    private var actionTitle: String { L10n.string("albumsync.bulk_action \(count.formatted())") }
    private var confirmTitle: String { L10n.string("contextmenu.restore") }
    private var confirmationMessage: String { L10n.string("albumsync.bulk_message") }

    /// The share of the photos that the run has checked.
    nonisolated static func progressFraction(processed: Int, total: Int) -> Double {
        total > 0 ? Double(processed) / Double(total) : 0
    }

    private func clearConfirmation() {
        showsConfirmation = false
        pending = nil
        runner.dismissConfirmation()
    }
}

struct BulkPhotoActivity: View {
    let runner: BulkPhotoActionRunner
    @State private var showProgress = false
    private var action: BulkPhotoActionRunner.Action { runner.action ?? .backUpAgain }

    var body: some View {
        VStack(spacing: 0) {
            if runner.isRunning, action == .keepDeleted || showProgress {
                VStack(alignment: .leading, spacing: 8) {
                    ActivityProgressRow(
                        title: nil, detail: progress,
                        fraction: BulkPhotoActionControls.progressFraction(
                            processed: runner.processed, total: runner.total)
                    )
                    .accessibilityIdentifier("backup.bulk.progress")
                    if action == .restore || action == .backUpAgain {
                        Text(
                            outcome(
                                completed: runner.completed, total: runner.total,
                                stayed: runner.processed - runner.completed)
                        )
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        Text(detail).font(.caption)
                    }
                    Button(L10n.string("action.cancel")) { runner.cancel() }
                        .accessibilityIdentifier("backup.bulk.cancel")
                }
                .padding()
                .background(.bar)
            } else if let summary = runner.summary, runner.showsResult {
                VStack(alignment: .leading, spacing: 8) {
                    if summary.cancelled { Text(L10n.string("backup.bulk_cancelled")) }
                    Text(outcome(completed: summary.completed, total: summary.total, stayed: summary.stayed))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("backup.bulk.result")
                    if summary.originalUnavailable {
                        Text(L10n.string("backup.issue_source_unavailable")).font(.caption)
                    } else if action != .backUpAgain || summary.total > 1 {
                        Text(detail).font(.caption)
                    }
                    Button(L10n.string("action.ok")) { runner.dismissSummary() }
                        .accessibilityLabel(L10n.string("backup.bulk_dismiss_result"))
                        .accessibilityIdentifier("backup.bulk.dismissResult")
                }
                .padding()
                .background(.bar)
            }
        }
        .task(id: runner.isRunning) {
            showProgress = false
            guard runner.isRunning else { return }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            showProgress = true
        }
    }

    /// Back Up Again only queues photos; a restore never means that the album already contains them.
    private var detail: String {
        switch action {
        case .backUpAgain, .keepDeleted, .hide, .show: L10n.string("backup.bulk_queued_detail")
        case .restore: L10n.string("albumsync.bulk_restored_detail")
        }
    }

    private var progress: String {
        runner.total == 1
            ? L10n.string("backup.bulk_progress_one \(runner.processed.formatted()) \(runner.total.formatted())")
            : L10n.string("backup.bulk_progress_other \(runner.processed.formatted()) \(runner.total.formatted())")
    }

    private func outcome(completed: Int, total: Int, stayed: Int) -> String {
        let (done, all, left) = (completed.formatted(), total.formatted(), stayed.formatted())
        switch (action == .restore, total == 1) {
        case (false, true): return L10n.string("backup.bulk_outcome_one \(done) \(all) \(left)")
        case (false, false): return L10n.string("backup.bulk_outcome_other \(done) \(all) \(left)")
        case (true, true): return L10n.string("albumsync.bulk_outcome_one \(done) \(all) \(left)")
        case (true, false): return L10n.string("albumsync.bulk_outcome_other \(done) \(all) \(left)")
        }
    }
}
