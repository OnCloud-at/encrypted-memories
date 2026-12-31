import PhotosCore
import SwiftUI

/// The form opens independently of the optional file, which only the person can save or share.
public struct BugReportSection: View {
    @Environment(\.openURL) private var openURL
    @State private var preparation = SupportReportPreparation()
    @State private var error: String?
    private let deliver: @MainActor (Data) async throws -> SupportReportPreparation.Delivery

    public init(deliver: @escaping @MainActor (Data) async throws -> SupportReportPreparation.Delivery) {
        self.deliver = deliver
    }

    public static var url: URL {
        #if os(macOS)
            AppBuildInfo().bugReportURL(platform: .macOS)
        #else
            AppBuildInfo().bugReportURL(platform: UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone)
        #endif
    }

    public var body: some View {
        Section {
            LabeledContent(L10n.string("settings.bug_report_action")) {
                Button(L10n.string("settings.bug_report_github")) {
                    error = nil
                    openURL(Self.url) { accepted in
                        if !accepted { error = L10n.string("settings.bug_report_support_failed") }
                    }
                }
                .accessibilityIdentifier("settings.reportBug")
            }
            LabeledContent {
                Button {
                    Task {
                        if await preparation.prepare(onStart: { error = nil }, deliver: deliver) == .failed {
                            error = L10n.string("settings.bug_report_export_failed")
                        }
                    }
                } label: {
                    HStack {
                        Text(L10n.string("settings.bug_report_download"))
                        if preparation.isPreparing { ProgressSpinner() }
                    }
                }
                .disabled(preparation.isPreparing)
                .accessibilityIdentifier("settings.saveSupportFile")
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("settings.bug_report_support_file"))
                    Text(L10n.string("settings.bug_report_instructions"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        } header: {
            Text(L10n.string("settings.help"))
        }
    }
}
