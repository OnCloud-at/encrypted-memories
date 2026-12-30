import PhotoLibraryBackupAdapter
import PhotosCore
import SwiftUI

/// The switch follows granted consent, including when a Photos permission request is declined.
public struct PhotoLibraryBackupToggle: View {
    private let controller: PhotoLibraryBackupController
    private let isAvailable: Bool
    let enableBackup: @MainActor () async -> Void
    let disableBackup: @MainActor () -> Void
    @State private var requestingAccess = false

    public init(
        _ controller: PhotoLibraryBackupController, isAvailable: Bool,
        enableBackup: (@MainActor () async -> Void)? = nil, disableBackup: (@MainActor () -> Void)? = nil
    ) {
        self.controller = controller
        self.isAvailable = isAvailable
        self.enableBackup = enableBackup ?? controller.enableBackup
        self.disableBackup = disableBackup ?? controller.disableBackup
    }

    public var body: some View {
        Toggle(
            L10n.string("settings.photos_backup_section"),
            isOn: Binding(get: { controller.isEnabled }, set: setEnabled)
        )
        .toggleStyle(.switch)
        .disabled(!controller.canChangeConsent(isAvailable: isAvailable) || (!controller.isEnabled && requestingAccess))
        .accessibilityIdentifier("backup.photos.toggle")
    }

    private func setEnabled(_ enabled: Bool) {
        guard enabled != controller.isEnabled else { return }
        if enabled {
            guard !requestingAccess, controller.canChangeConsent(isAvailable: controller.isAvailable) else { return }
            requestingAccess = true
            Task {
                await enableBackup()
                requestingAccess = false
            }
        } else {
            disableBackup()
        }
    }
}

public struct PhotoLibraryBackupActionButton: View {
    private let controller: PhotoLibraryBackupController
    private let isAvailable: Bool
    private let onPause: () -> Void
    private let onResume: () -> Void

    public init(
        _ controller: PhotoLibraryBackupController, isAvailable: Bool, onPause: @escaping () -> Void = {},
        onResume: @escaping () -> Void = {}
    ) {
        self.controller = controller
        self.isAvailable = isAvailable
        self.onPause = onPause
        self.onResume = onResume
    }

    public var body: some View {
        switch controller.settingsAction(isAvailable: isAvailable) {
        case .resume:
            Button(L10n.string("settings.photos_backup_resume")) {
                Task {
                    await controller.resumeBackup()
                    onResume()
                }
            }
            .accessibilityIdentifier("backup.resume")
        case .pause:
            Button(L10n.string("settings.photos_backup_pause")) {
                onPause()
                controller.pauseBackup()
            }
        case .backUpNow:
            Button(L10n.string("settings.backup_sync_now")) {
                Task { await controller.retryFailedAndSync() }
            }
        case nil:
            EmptyView()
        }
    }
}
