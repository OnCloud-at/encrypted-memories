import PhotosCore
import SwiftUI

/// The shared settings controls; each app supplies its native Settings container.
@MainActor
public struct PrivacySettingsContent: View {
    private let gate: AccessGate
    @State private var protection: ProtectedScopeSettings
    @AppStorage(AppSettingsKey.mapAndPlacesEnabled) private var mapAndPlacesEnabled =
        AppSettingsDefault.mapAndPlacesEnabled
    @AppStorage(AppSettingsKey.removeLocationWhenSharing) private var removeLocationWhenSharing =
        AppSettingsDefault.removeLocationWhenSharing
    #if os(iOS)
        @AppStorage(AppSettingsKey.blurAppPreview) private var blurAppPreview =
            AppSettingsDefault.blurAppPreview
    #endif
    @AppStorage(AppSettingsKey.widgetsEnabled) private var widgetsEnabled = AppSettingsDefault.widgetsEnabled

    public init(gate: AccessGate = AppProtection.gate) {
        self.gate = gate
        _protection = State(initialValue: ProtectedScopeSettings(gate: gate, scope: .app))
    }

    public var body: some View {
        Section(L10n.string("settings.privacy_app_lock")) {
            let title = AppLockCopy.switchTitle(for: gate.availability)
            let detail =
                gate.availability == .noDeviceLock
                ? AppLockCopy.noDeviceLockReason : L10n.string("settings.privacy_app_lock_footer")
            captionedToggle(title, detail, isOn: protection.enabled)
                .disabled(!protection.canChange)
            if gate.isEnabled(.app) {
                Picker(L10n.string("settings.privacy_app_lock_after"), selection: protection.gracePeriod) {
                    ForEach(ProtectedScopeGracePeriod.appOptions, id: \.self) { duration in
                        Text(AppLockCopy.delayTitle(duration)).tag(duration)
                    }
                }
                #if os(iOS)
                    .pickerStyle(.navigationLink)
                #else
                    .pickerStyle(.menu)
                #endif
                .disabled(!protection.canChange)
            }
            #if os(iOS)
                captionedToggle(
                    L10n.string("settings.privacy_blur_preview"),
                    L10n.string("settings.privacy_blur_preview_explanation"),
                    isOn: $blurAppPreview)
            #endif
        }
        Section(L10n.string("settings.privacy_places")) {
            captionedToggle(
                L10n.string("settings.privacy_map_and_places"),
                L10n.string("settings.privacy_map_explanation"),
                isOn: $mapAndPlacesEnabled)
            captionedToggle(
                L10n.string("settings.privacy_remove_location"),
                L10n.string("settings.privacy_remove_location_explanation"),
                isOn: $removeLocationWhenSharing)
        }
        Section(L10n.string("settings.privacy_widgets_section")) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(L10n.string("settings.privacy_widgets"), isOn: $widgetsEnabled)
                    .accessibilityIdentifier("settings.privacy.widgets")
                Text(L10n.string("settings.privacy_widgets_footer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.privacy.widgets.footer")
            }
        }
        .toggleStyle(.switch)
    }

    private func captionedToggle(_ title: String, _ detail: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
}
