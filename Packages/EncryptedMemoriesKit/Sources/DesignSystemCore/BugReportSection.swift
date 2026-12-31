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
            Button {
                error = nil
                openURL(Self.url) { accepted in
                    if !accepted { error = L10n.string("settings.bug_report_support_failed") }
                }
            } label: {
                Label(L10n.string("settings.bug_report_action"), systemImage: "ladybug")
            }
            .accessibilityIdentifier("settings.reportBug")
            Button {
                Task {
                    if await preparation.prepare(onStart: { error = nil }, deliver: deliver) == .failed {
                        error = L10n.string("settings.bug_report_export_failed")
                    }
                }
            } label: {
                HStack {
                    Label(L10n.string("settings.bug_report_download"), systemImage: "square.and.arrow.down")
                    if preparation.isPreparing { ProgressSpinner() }
                }
            }
            .disabled(preparation.isPreparing)
            .accessibilityIdentifier("settings.saveSupportFile")
            if let error { Text(error).foregroundStyle(.red) }
        } footer: {
            Text(L10n.string("settings.bug_report_instructions"))
        }
    }
}
