import AlbumSyncCore
import AppKit
import DesignSystem
import DesignSystemCore
import MLSearchCore
import MLSearchFeature
import MapFeature
import MediaCache
import MemoriesFeature
import PhotoLibraryBackupAdapter
import PhotosCore
import PrivacyFeature
import ProtonDriveBackend
import SwiftUI
import TimelineCore
import UploadCore
import UploadFeature

/// Native macOS settings window.
struct SettingsView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var paneHeight: CGFloat?
    @State private var showsHiddenMemories = false
    @AppStorage(AppSettingsKey.mapAndPlacesEnabled) private var mapAndPlacesEnabled =
        AppSettingsDefault.mapAndPlacesEnabled

    let isAccountAvailable: Bool
    let uploadCoordinator: UploadCoordinator?
    let backup: FolderBackupController?
    let photoBackup: PhotoLibraryBackupController?
    let albumSync: AlbumSyncController?
    let smartSearch: MLSmartSearchController?
    /// The account model, for the photos excluded from backup.
    let appModel: AppModel
    let refreshAccountInfo: @MainActor () async -> Void
    let signOut: () -> Void

    var body: some View {
        @Bindable var appModel = appModel
        MacSettingsTabs(areas: areas, selectedArea: $appModel.selectedSettingsTab, content: pane) { height in
            guard height != paneHeight else { return }
            withAnimation(reduceMotion || paneHeight == nil ? nil : .smooth(duration: 0.25)) {
                paneHeight = height
            }
        }
        .frame(width: MacSettingsTabs.width, height: paneHeight)
        .navigationTitle("sidebar.settings")
        .onChange(of: mapAndPlacesEnabled) { _, enabled in
            if !enabled {
                OfflineLibraryManager.shared.pauseMapAndPlaces()
                Task { await NativePlaceNameResolver.shared.cancelPending() }
            }
        }
        .task {
            await refreshAccountInfo()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                await refreshAccountInfo()
            }
        }
    }

    private var areas: [SettingsArea] {
        SettingsArea.allCases.filter {
            switch $0 {
            case .support, .about: true
            case .backup: isAccountAvailable && backup != nil
            case .smartSearch: isAccountAvailable && smartSearch != nil
            default: isAccountAvailable
            }
        }
    }

    private func pane(_ area: SettingsArea) -> AnyView {
        AnyView(Form { sections(area) }.formStyle(.grouped))
    }

    @ViewBuilder private func sections(_ area: SettingsArea) -> some View {
        switch area {
        case .account:
            AccountSettingsTab {
                dismissWindow()
                signOut()
            }
        case .support:
            Section {
                TipJarView()
            } header: {
                Text(L10n.string("settings.tip_jar_title"))
            } footer: {
                Text(L10n.string("settings.tip_jar_footer"))
            }
        case .backup:
            if let backup {
                BackupSettingsTab(
                    backup: backup, photoBackup: photoBackup, albumSync: albumSync,
                    uploadCoordinator: uploadCoordinator, appModel: appModel)
            }
        case .library:
            if let memories = appModel.onThisDayHiddenMemories.memories(for: appModel.onThisDayAccount) {
                Section(L10n.string("onthisday.title")) {
                    Button {
                        showsHiddenMemories = true
                    } label: {
                        HStack {
                            OnThisDayHiddenMemoriesLabel(memories: memories)
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("onThisDay.settings")
                    .sheet(isPresented: $showsHiddenMemories) {
                        VStack(alignment: .trailing) {
                            OnThisDayHiddenMemoriesView(
                                memories: memories, thumbnails: appModel.libraryWindowThumbnails)
                            Button(L10n.string("action.done")) { showsHiddenMemories = false }
                                .keyboardShortcut(.cancelAction)
                                .padding([.trailing, .bottom])
                        }
                        .frame(minWidth: 480, minHeight: 360)
                        .environment(\.isScrollEnabled, true)
                    }
                }
            }
            LibrarySettingsTab()
        case .smartSearch:
            if let smartSearch { SmartSearchSettingsSection(controller: smartSearch) }
        case .privacy:
            PrivacySettingsContent()
        case .about:
            SettingsAboutSections(icon: Image(nsImage: NSApplication.shared.applicationIconImage)) { data in
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "Encrypted-Memories-Support.json"
                panel.canCreateDirectories = true
                guard panel.runModal() == .OK, let url = panel.url else { return .dismissed }
                let hasScopedAccess = url.startAccessingSecurityScopedResource()
                defer { if hasScopedAccess { url.stopAccessingSecurityScopedResource() } }
                try OriginalExportWriter.writeData(data, to: url)
                return .delivered
            }
        }
    }
}

// MARK: - Folder backup

private struct BackupSettingsTab: View {
    let backup: FolderBackupController
    let photoBackup: PhotoLibraryBackupController?
    let albumSync: AlbumSyncController?
    let uploadCoordinator: UploadCoordinator?
    let appModel: AppModel
    @State private var showsExcludedPhotos = false
    /// The question about the drive at a folder's location (#1643).
    @State private var connectedDriveQuestion: ConnectedDriveQuestion?

    /// Apple Photos items through PhotoKit, watched-folder files through QuickLook.
    private var excludedThumbnail: @Sendable (PhotoUID) async -> CGImage? {
        let photos = PhotoKitLocalThumbnailLoader(request: PhotoKitPlatformImages.request)
        let files = appModel.backupController.map { PendingFolderMedia(access: $0.pendingAccess) }
        return { uid in
            if uid.localPendingNamespace == .file {
                return await files?.thumbnails(for: [uid], maxPixelSize: 120)[uid]?.image
            }
            return await photos.listThumbnail(for: uid)
        }
    }

    var body: some View {
        Group {
            if let photoBackup {
                Section {
                    PhotoLibraryBackupSection(controller: photoBackup)
                } header: {
                    Text(L10n.string("settings.photos_backup_scope"))
                }
            }
            if let albumSync {
                Section {
                    AlbumSyncSection(controller: albumSync)
                } header: {
                    Text("settings.albumsync_section")
                }
            }
            Section {
                if backup.folders.isEmpty {
                    Text("settings.backup_no_folders")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(backup.folders) { folder in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(folder.shownPath)
                                .font(.subheadline)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if backup.skippedCount.showsIncompleteNotice(for: folder) {
                                Text(L10n.string("backup.folder_incomplete"))
                                    .font(.footnote)
                                    .foregroundStyle(.orange)
                            }
                            if let notice = folder.notice {
                                Group {
                                    switch notice {
                                    case .driveNotConnected: Text("settings.backup_folder_not_connected")
                                    case .mustBeAddedAgain: Text("settings.backup_folder_stale")
                                    case .otherDriveConnected: Text("settings.backup_folder_other_drive")
                                    case .waitsForOtherFolder: Text("settings.backup_folder_waits_for_other_folder")
                                    case .waitsForOtherFolderToUseDrive:
                                        Text("settings.backup_folder_waits_for_other_folder_drive")
                                    case .waitsForOtherFolderHoldingLocation:
                                        Text("settings.backup_folder_waits_for_other_folder_before")
                                    }
                                }
                                .font(.footnote)
                                .foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        if folder.notice == .otherDriveConnected {
                            Button("settings.backup_folder_use_drive") {
                                connectedDriveQuestion = backup.connectedDriveQuestion(for: folder.id)
                            }
                            .controlSize(.small)
                            .disabled(backup.isSyncing)
                        }
                        Button(role: .destructive) {
                            backup.removeFolder(folder.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(backup.isSyncing)
                    }
                }
                Button("settings.backup_add_folder", action: pickFolder)
                    .disabled(backup.isSyncing)
                    .alert(
                        connectedDriveQuestion.map { Text("settings.backup_folder_use_drive_title \($0.folderPath)") }
                            ?? Text(""),
                        isPresented: Binding(
                            get: { connectedDriveQuestion != nil }, set: { if !$0 { connectedDriveQuestion = nil } }),
                        presenting: connectedDriveQuestion
                    ) { question in
                        Button(L10n.string("action.cancel"), role: .cancel) {}
                        Button("settings.backup_folder_use_drive_confirm") { backup.useConnectedDrive(question) }
                    } message: { question in
                        switch question.notBackedUpCount {
                        case nil: Text("settings.backup_folder_use_drive_message")
                        case 0?: Text("settings.backup_folder_use_drive_message_none")
                        case let count?: Text("settings.backup_folder_use_drive_message \(count)")
                        }
                    }
                if let message = backup.lastMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !backup.folders.isEmpty {
                    Divider()
                    if !backup.isAvailable {
                        Text("settings.backup_unavailable")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        folderSyncStatus
                    }
                }
            } header: {
                Text("settings.backup_folders_section")
            }

            if photoBackup?.isEnabled == true {
                Section {
                    Button {
                        showsExcludedPhotos = true
                    } label: {
                        HStack {
                            PendingExcludedPhotosEntryLabel(count: appModel.excludedPendingTiles.count)
                            Image(systemName: "chevron.right")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("backup.excludedPhotos")
                    .sheet(isPresented: $showsExcludedPhotos) {
                        MacExcludedPhotosSheet(appModel: appModel, thumbnail: excludedThumbnail)
                            .environment(\.isScrollEnabled, true)
                    }
                } footer: {
                    Text(L10n.string("settings.backup_excluded_footer"))
                }
            }

            BackupMobileDataSection(onChange: { photoBackup?.mobileDataSettingDidChange() })

            if let uploadCoordinator { ManualUploadSection(uploadCoordinator) }
        }
    }

    /// Presents the shared backup status for folder sync.
    @ViewBuilder
    private var folderSyncStatus: some View {
        let status = backup.status
        let display = BackupStatusPresentation(folder: status)
        HStack(alignment: .firstTextBaseline) {
            if status.phase == .waitingForWiFi {
                Image(systemName: BackupStatus.waitingForWiFiSymbolName)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(display.localizedHeadline)
                    .font(.subheadline.weight(.medium))
                BackupWaitExplanation(display)
                if let detail = display.localizedFolderDetail {
                    Text(detail)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if backup.isSyncing {
                Button("settings.backup_stop") { backup.stopSync() }
            } else {
                Button(L10n.string("settings.backup_sync_now")) { backup.syncNow() }
                    .disabled(backup.folders.isEmpty)
            }
        }
        if status.isActive || status.phase == .paused {
            if let fraction = status.fractionCompleted {
                ActivityProgressBar(fraction: fraction, accessibilityLabel: status.localizedTitle)
            } else {
                ProgressSpinner()  // Totals are unknown during scanning.
            }
            if let name = status.currentItemName {
                Text(name)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        if let skipped = status.localizedSkippedUnsupportedFiles {
            Text(skipped).font(.footnote).foregroundStyle(.secondary)
        }
        if let total = status.totalConsidered, total > 0 {
            VStack(alignment: .leading, spacing: 3) {
                // A finished backup shows one total: the files it left out never need the person (#1706).
                Text(
                    status.phase == .completed
                        ? L10n.string("counts.backed_up \(status.backedUp.formatted())")
                        : L10n.string(
                            "counts.backed_up \(L10n.ofTotal(status.backedUp, of: status.backupTargetCount ?? total))")
                )
                if status.skippedRemoteDeletions > 0 {
                    Text("settings.backup_row_skipped_deleted \(status.skippedRemoteDeletions)")
                }
                if status.waitingRetry > 0 {
                    Text("settings.backup_row_blocked \(status.waitingRetry)")
                }
                if status.listedParked > 0, status.phase != .needsAttention {
                    // Final files are calm, but never silent: the folder row has no info or list for them (#1706). A
                    // status that asks the person counts them in its own detail line.
                    Text(L10n.string("backup.detail_attention \(status.listedParked)"))
                }
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = NSLocalizedString("settings.backup_add_folder_prompt", comment: "folder picker confirm button")
        if panel.runModal() == .OK, let url = panel.url {
            backup.addFolder(url)
        }
    }
}

// MARK: - Account

private struct AccountSettingsTab: View {
    let signOut: () -> Void
    @State private var account = AccountInfo.shared
    @State private var confirmSignOut = false

    var body: some View {
        Group {
            SettingsAccountSection(
                email: account.primaryEmail, used: account.driveUsedSpaceBytes, maximum: account.driveMaxSpaceBytes)
            Section {
                Button(L10n.string("settings.sign_out"), role: .destructive) { confirmSignOut = true }
                    .signOutConfirmation(isPresented: $confirmSignOut, onConfirm: signOut)
            } header: {
                Text("settings.this_mac")
            } footer: {
                Text("settings.sign_out_help")
            }
        }
    }
}

// MARK: - Library / Cache

private struct LibrarySettingsTab: View {
    @State private var offline = OfflineLibraryManager.shared
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var cacheSize: Int64 = 0
    @State private var storagePressure: LibraryStoragePressure = .normal

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("settings.offline_cache_label")).font(.subheadline.weight(.medium))
                    Text(L10n.fileSize(cacheSize))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    if deleting {
                        ProgressSpinner()
                    } else {
                        Text("settings.delete_offline_cache_button")
                    }
                }
                .disabled(deleting)
                .alert(L10n.string("settings.clear_cache_title"), isPresented: $confirmDelete) {
                    Button(L10n.string("action.cancel"), role: .cancel) {}
                    Button(L10n.string("action.delete"), role: .destructive) { delete() }
                } message: {
                    Text(L10n.string("settings.clear_cache_message"))
                }
            }
        } header: {
            Text("settings.storage_section")
        } footer: {
            Text("settings.offline_cache_detail")
            if storagePressure != .normal { Text(L10n.string("settings.storage_pressure")) }
        }
        .observesStoragePressure($storagePressure)
        .task(id: offline.diskCaches) {
            await offline.diskCaches.followDiskChanges { await refreshSize() }
        }
    }

    private func refreshSize() async {
        let status = await OfflineLibraryManager.shared.refreshStatus()
        cacheSize = status.totalCacheSizeBytes
    }

    private func delete() {
        deleting = true
        let removal = offline.deleteOfflineCache()
        Task {
            await removal.value
            await refreshSize()
            deleting = false
        }
    }
}

/// Renders Photos-library backup consent, permission, and status state.
private struct PhotoLibraryBackupSection: View {
    let controller: PhotoLibraryBackupController
    @State private var rowModel = BackupStatusRowModel()
    @State private var showFailedList = false

    var body: some View {
        let isAvailable = controller.isAvailable
        Group {
            PhotoLibraryBackupToggle(controller, isAvailable: isAvailable)
            if !isAvailable {
                Text("settings.backup_unavailable")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                if !controller.isEnabled {
                    Text(L10n.string("settings.photos_backup_explainer"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if controller.accessState.isDenied {
                        PhotoBackupAccessNote(access: controller.accessState).font(.footnote)
                    }
                } else {
                    let display = rowModel.displayed
                    // Icon, headline, and action share the headline's first line; details stay below.
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        BackupStatusIcon(display.accessory)
                            .frame(width: 18, height: 20, alignment: .center)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(display.localizedHeadline)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ProtonColor.textNorm)
                                .fixedSize(horizontal: false, vertical: true)
                                .contentTransition(.opacity)
                            let details = BackupStatusDetails(display) { showFailedList = true }
                            details
                            BackupWaitExplanation(display)
                            details.warning
                            if let hint = display.localizedLargeBackupHint {
                                // A large first backup runs: what makes it faster on a Mac (#275).
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(ProtonColor.textWeak)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                            details.links
                            details.progress.controlSize(.small).padding(.top, 3)
                                .accessibilityHidden(display.progressFraction == nil)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .sheet(isPresented: $showFailedList) {
                            MacFailedBackupSheet(source: .backup(controller))
                        }

                        PhotoLibraryBackupActionButton(controller, isAvailable: isAvailable)
                    }
                    if display.asksForPhotoAccess || controller.accessState == .limited {
                        PhotoBackupAccessNote(access: display.asksForPhotoAccess ? .denied : controller.accessState)
                            .font(.footnote)
                    }
                    if let message = controller.lastMessage {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .onAppear { rowModel.ingest(controller.status) }
        .onChange(of: controller.status) { _, status in rowModel.ingest(status) }
        .onDisappear {
            // The person saw a completed first backup here; next time it shows as a plain completion.
            controller.firstBackupScreenSeen()
            rowModel.cancel()
        }
    }
}

/// The photos excluded from the backup, in a sheet over the Backup settings.
private struct MacExcludedPhotosSheet: View {
    let appModel: AppModel
    let thumbnail: @Sendable (PhotoUID) async -> CGImage?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.string("backup.excluded_title"))
                    .font(.headline)
                Spacer()
                Button(L10n.string("backup.failed_sheet_done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            PendingExcludedPhotosList(tiles: appModel.excludedPendingTiles, thumbnail: thumbnail) { tile in
                await (appModel.pendingGrid?.restore([tile.item.uid]) ?? false)
            }
        }
        .frame(width: 520, height: 380)
    }
}

private struct MacFailedBackupSheet: View {
    let source: BackupProblemSheetSource

    var body: some View {
        BackupProblemScreen(
            source: source,
            load: PhotoKitLocalThumbnailLoader.problemListPreviews(request: PhotoKitPlatformImages.request)
                .listThumbnail(for:)
        )
        .frame(minWidth: 700, idealWidth: 800, minHeight: 420, idealHeight: 550)
        .environment(\.isScrollEnabled, true)
    }
}

/// Renders selected local-album mappings from the shared sync controller.
/// Removing a row keeps the Proton album and its mapping.
private struct AlbumSyncSection: View {
    let controller: AlbumSyncController
    @State private var showPicker = false
    @State private var problemListAlbumID: String?

    var body: some View {
        if !controller.isAvailable {
            Text("settings.backup_unavailable")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            if controller.selectedAlbums.isEmpty {
                Text(L10n.string("settings.albumsync_explainer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(controller.selectedAlbums) { album in
                selectedRow(album)
            }
            if controller.isSyncing {
                syncProgress
            }
            if controller.accessState.isDenied {
                Text("settings.photos_backup_denied_macos")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if let message = controller.lastMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(controller.lastMessageStyle == .information ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button {
                    showPicker = true
                } label: {
                    Label(L10n.string("settings.albumsync_add_albums"), systemImage: "plus")
                }
                Spacer()
                if controller.isSyncing {
                    Button("settings.backup_stop") { controller.stopSync() }
                } else {
                    Button(L10n.string("settings.albumsync_sync_all")) { controller.syncSelected() }
                        .disabled(controller.selectedAlbums.isEmpty)
                }
            }
            .sheet(isPresented: $showPicker) {
                AlbumPickerSheet(controller: controller)
                    .environment(\.isScrollEnabled, true)
            }
            .sheet(
                isPresented: Binding(
                    get: { problemListAlbumID != nil }, set: { if !$0 { problemListAlbumID = nil } })
            ) {
                if let problemListAlbumID {
                    MacFailedBackupSheet(source: .album(controller, albumID: problemListAlbumID))
                }
            }
            .albumSyncConflict(controller)
        }
    }

    @ViewBuilder
    private func selectedRow(_ album: AlbumSyncController.SelectedAlbum) -> some View {
        let isActive = controller.isActive(album)
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    if let count = album.assetCount {
                        Text(L10n.string("settings.albumsync_photo_count \(count)"))
                    }
                    if !isActive, album.showsProblemList {
                        // Opens the shared problem list with this album's photos; Sync now is the retry.
                        Button {
                            problemListAlbumID = album.id
                        } label: {
                            HStack(spacing: 2) {
                                Text(album.localizedRowStatusDescription)
                                Image(systemName: "chevron.right").font(.caption2)
                            }
                            .foregroundStyle(album.statusColor(isActive: isActive))
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("albumsync.notInAlbum.\(album.id)")
                    } else {
                        Text(isActive ? controller.progress.localizedTitle : album.localizedRowStatusDescription)
                            .foregroundStyle(album.statusColor(isActive: isActive))
                    }
                }
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer()
            if isActive {
                ProgressSpinner()
            } else if album.state == .needsDecision {
                Button(L10n.string("settings.albumsync_decide")) { controller.presentConflict(albumID: album.id) }
                    .controlSize(.small)
            }
            Button {
                controller.removeFromSelection(album.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(isActive)
            .help(L10n.string("settings.albumsync_remove"))
            .accessibilityLabel(Text(L10n.string("settings.albumsync_remove")))
        }
    }

    private var syncProgress: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let detail = controller.progress.localizedDetail {
                Text(detail)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressSpinner()
        }
    }
}

/// The album picker. Confirmation replaces the full selection.
/// Opening the sheet is the explicit user action that may trigger the photo-access prompt.
private struct AlbumPickerSheet: View {
    let controller: AlbumSyncController
    @Environment(\.dismiss) private var dismiss

    @State private var draft: Set<String> = []
    @State private var searchText = ""
    @State private var didLoad = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string("settings.albumsync_picker_title"))
                    .font(.headline)
                TextField(L10n.string("settings.albumsync_picker_search"), text: $searchText)
                    .textFieldStyle(.roundedBorder)
            }
            .padding()

            Divider()

            switch controller.pickerContent(matching: searchText, didLoad: didLoad) {
            case .loading:
                ProtonLoadingView()
            case .accessDenied:
                AlbumPickerUnavailableView(
                    accessDeniedMessage: String(localized: "settings.photos_backup_denied_macos"))
            case .noAlbums:
                AlbumPickerUnavailableView()
            case .noMatches:
                AlbumPickerUnavailableView(searchText: searchText)
            case .list(let albums):
                List(albums) { album in
                    Toggle(isOn: draftBinding(album.id)) {
                        HStack {
                            Text(album.title)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(L10n.string("settings.albumsync_photo_count \(album.assetCount)"))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .listStyle(.inset)
            }

            Divider()

            HStack {
                Text(L10n.string("settings.albumsync_picker_selected \(draft.count)"))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.string("action.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.string("settings.albumsync_picker_apply")) {
                    controller.applySelection(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 420, height: 480)
        .task {
            await controller.loadAvailableAlbums()
            if !didLoad {
                draft = controller.selectedAlbumIDs
                didLoad = true
            }
        }
    }

    private func draftBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { draft.contains(id) },
            set: { checked in
                if checked { draft.insert(id) } else { draft.remove(id) }
            }
        )
    }
}
