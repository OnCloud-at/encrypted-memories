import DesignSystemCore
import Foundation
import MediaCacheUIKitAdapter
import PhotoLibraryBackupAdapter
import Photos
import PhotosCore
import PhotosUI
import SwiftUI
import UIKit
import UploadCore
import UploadFeature

/// Backup settings for iOS and iPadOS. The shared `PhotoLibraryBackupController` owns every state and
/// action; this screen is layout only.
struct MobileBackupScreen: View {
    @Environment(MobileLibraryModel.self) private var libraryModel
    let controller: PhotoLibraryBackupController
    let uploadCoordinator: UploadCoordinator?
    @State private var showFailedList = false

    var body: some View {
        let excludedCount = libraryModel.excludedPendingTiles.count
        List {
            MobilePhotoBackupSections(
                controller: controller, excludedCount: excludedCount, showFailedList: $showFailedList)
            if let uploadCoordinator { ManualUploadSection(uploadCoordinator) }
        }
        .mobileNavigationTitle(String(localized: "settings.section_backup"))
        // The backup screen is shown in a sheet that covers the root; it asks itself while nothing covers it (#1108).
        .continuedBackupPrompt(controller: controller)
        .navigationDestination(isPresented: $showFailedList) {
            BackupProblemScreen(source: .backup(controller), load: problemPreviews)
        }
    }
}

/// A synthetic identifier must not reach PhotoKit. Even a failed lookup can prompt for Photos access.
private func backupListThumbnail(using loader: PhotoKitLocalThumbnailLoader) -> BackupProblemPreviewModel.Loader {
    #if DEBUG
        if MobileUITestLaunch.isRequested {
            return { uid in await MobileSignedInFixture.backupProblemThumbnail(for: uid) }
        }
    #endif
    return { uid in await loader.listThumbnail(for: uid) }
}

/// The photos excluded from the backup, one level below the Backup settings.
private struct MobileExcludedPhotosScreen: View {
    @Environment(MobileLibraryModel.self) private var libraryModel
    #if DEBUG
        @State private var fixturePreviewLoaded: Bool?
    #endif

    private var thumbnail: BackupProblemPreviewModel.Loader {
        let load = backupListThumbnail(using: .init(request: PhotoKitPlatformImages.request))
        #if DEBUG
            // The offline test needs a positive result. PhotoKit does not always show a permission alert.
            if MobileUITestLaunch.isRequested {
                return { uid in
                    let image = await load(uid)
                    await MainActor.run { fixturePreviewLoaded = image != nil }
                    return image
                }
            }
        #endif
        return load
    }

    var body: some View {
        PendingExcludedPhotosList(tiles: libraryModel.excludedPendingTiles, thumbnail: thumbnail) { tile in
            // The pending grid answers with a cancellation error when it refuses the photo, so any thrown
            // error means the photo did not go back into the backup.
            (try? await libraryModel.restoreItems([tile.item])) != nil
        }
        #if DEBUG
            .accessibilityIdentifier(
                fixturePreviewLoaded == true ? "backup.excluded.preview" : "backup.excluded.missing",
                isEnabled: fixturePreviewLoaded != nil)
        #endif
        .mobileNavigationTitle(L10n.string("backup.excluded_title"))
    }
}

/// The Backup entry of the settings list. Its value uses the same stabilized status as the backup
/// screen, so a short scan does not make the value flicker.
struct MobileBackupSettingsLabel: View {
    let controller: PhotoLibraryBackupController
    @State private var rowModel = BackupStatusRowModel()

    var body: some View {
        let summary = BackupSettingsSummary(
            isAvailable: controller.isAvailable,
            isEnabled: controller.isEnabled,
            isUserPaused: controller.isUserPaused,
            display: rowModel.displayed
        )
        LabeledContent {
            Text(summary.localizedValue)
                .foregroundStyle(summary.needsAttention ? .orange : ProtonColor.textWeak)
        } label: {
            Label(String(localized: "settings.section_backup"), systemImage: "icloud.and.arrow.up")
        }
        .accessibilityIdentifier("backup.settings")
        .onAppear { rowModel.ingest(controller.status) }
        .onChange(of: controller.status) { _, status in rowModel.ingest(status) }
        .onDisappear { rowModel.cancel() }
    }
}

// MARK: - Photos library backup (shared cross-platform controller, native mobile presentation)

/// Enable/permission/progress sections for Photos-library backup. All state, counts, and wording come
/// from the shared `PhotoLibraryBackupController` + `BackupStatus`; this view is layout only.
private struct MobilePhotoBackupSections: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(MobileSceneContext.self) private var sceneContext
    @AppStorage(AppSettingsKey.keepDisplayAwakeDuringForegroundBackup)
    private var keepDisplayAwake = AppSettingsDefault.keepDisplayAwakeDuringForegroundBackup
    @State var controller: PhotoLibraryBackupController
    let excludedCount: Int
    @State private var rowModel = BackupStatusRowModel()
    @Binding var showFailedList: Bool

    var body: some View {
        if !controller.isAvailable {
            Section {
                Text(String(localized: "settings.photos_backup_unavailable"))
                    .font(.footnote)
                    .foregroundStyle(ProtonColor.textWeak)
            }
        } else if !controller.isEnabled {
            Section {
                if controller.accessState.isDenied {
                    photoAccessDeniedNote
                } else {
                    Button(L10n.string("settings.photos_backup_enable")) {
                        Task {
                            await controller.enableBackup()
                        }
                    }
                    .foregroundStyle(ProtonColor.primary)
                }
            } footer: {
                Text(L10n.string("settings.photos_backup_explainer"))
            }
        } else {
            Section {
                statusRow
                    // The row contains several independent actions. Borderless buttons keep the row style
                    // from forwarding one tap to every action.
                    .buttonStyle(.borderless)

                if let message = controller.lastMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if rowModel.displayed.asksForPhotoAccess {
                    // The backup is on, but the app may not read the photos: the way to the access (#1731).
                    VStack(alignment: .leading, spacing: 6) {
                        photoAccessDeniedNote
                    }
                    .buttonStyle(.borderless)
                }

                if controller.accessState == .limited {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.string("settings.photos_backup_limited"))
                            .font(.footnote)
                            .foregroundStyle(ProtonColor.textWeak)
                        Button(String(localized: "settings.photos_backup_manage_selection")) {
                            presentLimitedLibraryPicker()
                        }
                        .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                }
            } footer: {
                Text(String(localized: "settings.photos_backup_background_note"))
            }
        }

        if controller.isEnabled {
            Section {
                NavigationLink {
                    MobileExcludedPhotosScreen()
                } label: {
                    PendingExcludedPhotosEntryLabel(count: excludedCount)
                }
                .accessibilityIdentifier("backup.excludedPhotos")
            } footer: {
                Text(L10n.string("settings.backup_excluded_footer"))
            }
        }

        if controller.isAvailable && controller.isEnabled {
            BackupMobileDataSection(onChange: { controller.mobileDataSettingDidChange() })

            Section {
                Toggle(isOn: $keepDisplayAwake) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.string("settings.photos_backup_keep_display_awake"))
                        Text(L10n.string("settings.photos_backup_keep_display_awake_detail"))
                            .font(.caption)
                            .foregroundStyle(ProtonColor.textWeak)
                    }
                }
                .onChange(of: keepDisplayAwake) { _, _ in
                    PhotoBackupBackgroundCoordinator.shared.displayPreferenceDidChange()
                }
            } footer: {
                // While a large first backup runs, the footer of the display setting says what makes it faster (#275).
                if let hint = rowModel.displayed.localizedLargeBackupHint {
                    Text(hint)
                }
            }

            Section {
                Button(L10n.string("settings.photos_backup_disable"), role: .destructive) {
                    PhotoBackupBackgroundCoordinator.shared.backupStopped()
                    controller.disableBackup()
                }
            }
        }
    }

    /// Missing Photos access and the way to grant it, for a backup that is off or on.
    @ViewBuilder private var photoAccessDeniedNote: some View {
        Text(String(localized: "settings.photos_backup_denied_ios"))
            .font(.footnote)
            .foregroundStyle(.orange)
        Button(String(localized: "settings.photos_backup_open_settings")) {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        }
    }

    /// Keeps the headline and detail slots stable while text changes. `BackupStatusPresentation` supplies
    /// localized wording and counts for every platform.
    @ViewBuilder private var statusRow: some View {
        let display = rowModel.displayed

        // Icon, headline, and action share the headline's first line; details stay below.
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            BackupStatusIcon(display.accessory)
                .frame(width: 20, height: 24, alignment: .center)

            VStack(alignment: .leading, spacing: 3) {
                Text(display.localizedHeadline)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ProtonColor.textNorm)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: display.headlineKey)

                statusDetails(display)

                if let reason = display.localizedWaitExplanation {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(ProtonColor.textWeak)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if let systemIssue = display.localizedSystemIssue {
                    Text(systemIssue)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if let review = display.localizedReviewAction {
                    // Tappable: opens the list with the photos and the cause that the person can fix.
                    Button {
                        showFailedList = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(review)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("backup.failedItems")
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if let waiting = display.localizedWaitingDetail {
                    Button {
                        showFailedList = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(waiting)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                        .foregroundStyle(ProtonColor.textWeak)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("backup.waitingItems")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 8) {
                if controller.isUserPaused {
                    Button(L10n.string("settings.photos_backup_resume")) {
                        Task {
                            await controller.resumeBackup()
                            PhotoBackupBackgroundCoordinator.shared.backupResumed(controller: controller)
                        }
                    }
                    .font(.footnote)
                    .accessibilityIdentifier("backup.resume")
                } else if controller.isSyncing {
                    Button(L10n.string("settings.photos_backup_pause")) {
                        PhotoBackupBackgroundCoordinator.shared.backupPaused()
                        controller.pauseBackup()
                    }
                    .font(.footnote)
                } else {
                    Button(String(localized: "settings.photos_backup_sync_now")) {
                        Task {
                            await controller.retryFailedAndSync()
                        }
                    }
                    .font(.footnote)
                }
            }
        }
        .animation(
            reduceMotion ? nil : .smooth(duration: 0.28),
            value: display.detailLayout
        )
        .onAppear { rowModel.ingest(controller.status) }
        .onChange(of: controller.status) { _, status in rowModel.ingest(status) }
        .onDisappear {
            // The person saw a completed first backup on this screen; next time it shows as a plain completion.
            controller.firstBackupScreenSeen()
            rowModel.cancel()
        }
    }

    /// Scanning and terminal states stay compact. A known-total active pass expands once, then
    /// reserves its count and bar slots so resource changes cannot move the row.
    @ViewBuilder private func statusDetails(_ display: BackupStatusPresentation) -> some View {
        if display.detailLayout == .progress {
            VStack(alignment: .leading, spacing: 3) {
                subtitleSlot(display, reservesSpace: true)
                leftSlot(display)
                progressSlot(display)
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        } else {
            VStack(alignment: .leading, spacing: 3) {
                subtitleSlot(display, reservesSpace: false)
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @ViewBuilder private func subtitleSlot(
        _ display: BackupStatusPresentation,
        reservesSpace: Bool
    ) -> some View {
        if reservesSpace {
            let line = display.reservedSubtitle
            Text(verbatim: line.displayText)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(ProtonColor.textWeak)
                .contentTransition(.numericText())
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(line.isEmpty ? 0 : 1)
                .accessibilityHidden(line.isEmpty)
        } else if display.localizedSubtitle != nil || !display.infoLines.isEmpty {
            // The info stays reachable also when no photo is backed up and the count line is empty.
            HStack(spacing: 4) {
                if let subtitle = display.localizedSubtitle {
                    Text(subtitle)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(ProtonColor.textWeak)
                        .contentTransition(.numericText())
                        .fixedSize(horizontal: false, vertical: true)
                }
                BackupStatusInfoButton(lines: display.infoLines) { showFailedList = true }
                    .font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Items left and upload speed. The slot is always present in the progress layout, so a changing speed or a
    /// vanishing count cannot move the bar.
    @ViewBuilder private func leftSlot(_ display: BackupStatusPresentation) -> some View {
        let line = display.reservedLeftLine
        Text(verbatim: line.displayText)
            .font(.caption.monospacedDigit())
            .foregroundStyle(ProtonColor.textWeak)
            .contentTransition(.numericText())
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(display.localizedLeftAccessibilityLabel ?? "")
            .accessibilityAddTraits(.updatesFrequently)
            .accessibilityHidden(line.isEmpty)
            .accessibilityIdentifier("backup.left")
    }

    /// The durable-item bar stays below its actual count. Scanning stays indeterminate in the row's activity icon.
    @ViewBuilder private func progressSlot(_ display: BackupStatusPresentation) -> some View {
        if let fraction = display.progressBarFraction {
            ActivityProgressBar(
                fraction: fraction, accessibilityLabel: display.localizedHeadline,
                accessibilityValue: display.localizedSubtitle ?? ""
            )
            .accessibilityIdentifier("backup.progress")
            .frame(height: 4)
        } else {
            Color.clear.frame(height: 4)
        }
    }

    /// The system's limited-library selection UI (iOS/iPadOS only - the picker is UIKit-hosted,
    /// which is exactly why this call lives in the app layer, not the shared adapter).
    private func presentLimitedLibraryPicker() {
        guard let presenter = sceneContext.topmostPresenter else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
    }
}

private var problemPreviews: BackupProblemPreviewModel.Loader {
    backupListThumbnail(using: .problemListPreviews(request: PhotoKitPlatformImages.request))
}

struct MobileFailedBackupSheet: View {
    let albumSync: AlbumSyncController
    let albumID: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            BackupProblemScreen(source: .album(albumSync, albumID: albumID), load: problemPreviews)
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
    }
}
