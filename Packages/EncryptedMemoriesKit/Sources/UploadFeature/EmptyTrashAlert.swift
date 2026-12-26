import DesignSystemCore
import PhotosCore
import SwiftUI
import UploadCore

extension View {
    public func emptyTrashAlert(
        _ prompt: Binding<RecentlyDeletedEmptying.Prompt?>, includesProtonTrash: Bool,
        duplicates: (any ExactDuplicateMerging)?, directory: URL?, empty: @escaping () -> Void
    ) -> some View {
        modifier(
            EmptyTrashAlert(
                prompt: prompt, includesProtonTrash: includesProtonTrash, duplicates: duplicates,
                directory: directory, empty: empty))
    }
}

private struct EmptyTrashAlert: ViewModifier {
    @Binding var prompt: RecentlyDeletedEmptying.Prompt?
    let includesProtonTrash: Bool
    let duplicates: (any ExactDuplicateMerging)?
    let directory: URL?
    let empty: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var reportFailed = false

    func body(content: Content) -> some View {
        content
            .task(id: prompt) {
                guard prompt == .checking else { return }
                let result = await RecentlyDeletedEmptying.Prompt.prepare(
                    includesProtonTrash: includesProtonTrash, checkingMergesWith: duplicates,
                    accountDataDirectory: directory)
                if !Task.isCancelled { prompt = result }
            }
            .alert(
                L10n.string(prompt == .confirm ? "trash.empty_title" : "trash.empty_failed_title"),
                isPresented: Binding(
                    get: { prompt != nil && prompt != .checking }, set: { if !$0 { prompt = nil } }),
                presenting: prompt
            ) { state in
                if state == .confirm {
                    Button(L10n.string("trash.empty_confirm"), role: .destructive, action: empty)
                    Button(L10n.string("action.cancel"), role: .cancel) {}
                } else {
                    if state == .failed(.journalUnreadable) {
                        Button(L10n.string("settings.bug_report_action")) {
                            openURL(BugReportSection.url) { reportFailed = !$0 }
                        }
                    }
                    Button(L10n.string("action.ok"), role: .cancel) {}
                }
            } message: { state in
                switch state {
                case .confirm: Text(L10n.string("trash.empty_message"))
                case .failed(.mergeWaits): Text(L10n.string("trash.empty_blocked_merge_message"))
                case .failed(.journalUnreadable): Text(L10n.string("trash.empty_blocked_journal_message"))
                case .failed(.unknown): Text(L10n.string("trash.empty_failed_message"))
                case .checking: EmptyView()
                }
            }
            .alert(L10n.string("settings.bug_report_support_failed"), isPresented: $reportFailed) {
                Button(L10n.string("action.ok"), role: .cancel) {}
            }
    }
}
