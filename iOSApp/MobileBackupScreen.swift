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

    var body: some View {
        let excludedCount = libraryModel.excludedPendingTiles.count
        List {
            MobilePhotoBackupSections(controller: controller, excludedCount: excludedCount)
            if let uploadCoordinator {
                MobileManualUploadCheckSection(
                    status: BackupStatus(manualUploadCheck: uploadCoordinator.preparationStatus)
                )
            }
        }
        .mobileNavigationTitle(String(localized: "settings.section_backup"))
        // The backup screen is shown in a sheet that covers the root; it asks itself while nothing covers it (#1108).
        .continuedBackupPrompt(controller: controller)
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

/// Status of the duplicate check that runs before manual uploads. The section appears only while the
/// check runs or has results.
private struct MobileManualUploadCheckSection: View {
    let status: BackupStatus

    var body: some View {
        let total = status.totalConsidered ?? 0
        if status.isActive || total > 0 || status.needsAttentionCount > 0 {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: status.isActive ? "arrow.trianglehead.2.clockwise" : "checkmark.shield")
                        .foregroundStyle(status.isActive ? ProtonColor.primary : ProtonColor.textWeak)
                        .frame(width: 18)
                        .spinsWhileActive(status.isActive)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(status.localizedTitle)
                                .foregroundStyle(ProtonColor.textNorm)
                            Spacer()
                            if total > 0 {
                                Text(L10n.string("counts.checked \(L10n.ofTotal(status.checked, of: total))"))
                                    .font(.footnote)
                                    .foregroundStyle(ProtonColor.textWeak)
                                    .monospacedDigit()
                            }
                        }
                        if total > 0 {
                            if let fraction = status.fractionCompleted {
                                ActivityProgressBar(fraction: fraction, accessibilityLabel: status.localizedTitle)
                            } else {
                                ProgressSpinner()
                            }
                            details
                        } else if status.needsAttentionCount > 0 {
                            details
                        }
                    }
                }
            } header: {
                Text(L10n.string("settings.backup_uploads_section"))
            } footer: {
                Text(L10n.string("settings.upload_check_idle_help"))
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 2) {
            if status.alreadyBackedUp > 0 {
                Text(L10n.string("settings.upload_check_duplicates \(status.alreadyBackedUp)"))
            }
            if status.needsAttentionCount > 0 {
                Text(L10n.string("settings.upload_check_attention \(status.needsAttentionCount)"))
            }
        }
        .font(.footnote)
        .foregroundStyle(ProtonColor.textWeak)
        .monospacedDigit()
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
    @State private var showFailedList = false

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

                if let reason = display.localizedWaitingForWiFiDetail {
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
        .sheet(isPresented: $showFailedList) {
            MobileFailedBackupSheet(controller: controller)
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

/// Tapping "N nicht gesichert" opens this: a plain-language list of exactly which files failed and
/// why. Deleted-from-device files are marked permanent (retrying can't help and no retry is offered
/// for them); everything else can be retried here and is also auto-retried on the next app launch.
/// An album row opens the same sheet with its last-run photos and restores a trashed copy through the shared
/// controller. Sync now on the album row retries the album.
struct MobileFailedBackupSheet: View {
    let source: BackupProblemSheetSource
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var pagedList: BackupProblemListSession
    @State private var sessionSourceID: String
    @State private var previews = Self.makePreviews()
    @State private var deletionItem: BackupFailedItem?
    @State private var personReadTask: Task<Void, Never>?

    init(controller: PhotoLibraryBackupController) {
        self.init(source: .backup(controller))
    }

    init(albumSync: AlbumSyncController, albumID: String) {
        self.init(source: .album(albumSync, albumID: albumID))
    }

    private init(source: BackupProblemSheetSource) {
        self.source = source
        _pagedList = State(initialValue: source.makeSession())
        _sessionSourceID = State(initialValue: source.id)
    }

    private static func makePreviews() -> BackupProblemPreviewModel {
        BackupProblemPreviewModel(
            load: backupListThumbnail(using: .problemListPreviews(request: PhotoKitPlatformImages.request)))
    }

    private var controller: PhotoLibraryBackupController? { source.backupController }

    private var sourceID: String { source.id }

    private var items: [BackupFailedItem] { source.items(of: pagedList, madeFor: sessionSourceID) }

    private var presentation: BackupProblemListPresentation {
        source.presentation(of: pagedList, madeFor: sessionSourceID)
    }

    private func prepareSession() {
        guard source.needsNewSession(pagedList, madeFor: sessionSourceID) else { return }
        let previous = pagedList
        pagedList = source.makeSession()
        sessionSourceID = sourceID
        personReadTask?.cancel()
        Task { await previous.shutdown() }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch presentation {
                case .loading, .unavailable, .empty:
                    BackupProblemListStateView(presentation) {
                        pagedList.requestRefresh()
                    }
                case .list:
                    List {
                        BackupProblemSections(rows: pagedList.rows) { item in
                            BackupProblemRow(item: item, previews: previews)
                                .onAppear { pagedList.requestNextPage(near: item) }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if offersDecision(item) { deletionItem = item }
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(offersDecision(item) ? .isButton : [])
                                .accessibilityIdentifier("backup.failedItem.\(item.filename)")
                                .contextMenu {
                                    if offersDecision(item) {
                                        deletionActions(for: item, place: "menu")
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: fullSwipeIsSafe(item)) {
                                    if offersDecision(item) {
                                        deletionActions(for: item, place: "swipe")
                                    } else if item.isPermanent, let controller {
                                        Button(L10n.string("backup.failed_item_dismiss")) {
                                            pagedList.resolveDecision(item) {
                                                controller.dismissFailedItem(
                                                    item, revisions: pagedList.listedRevisions(of: item))
                                            }
                                        }
                                        .tint(ProtonColor.textWeak)
                                        .accessibilityIdentifier(
                                            "backup.dismissFailedItem.swipe.\(item.filename)")
                                    }
                                }
                        }
                    }
                    #if DEBUG
                        .modifier(PagingFixtureDriver(session: pagedList))
                    #endif
                }
            }
            // Inside the stack, so the List insets its last rows above the fixed area instead of under it.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                BackupProblemActionArea(message: source.owns(sessionSourceID) ? pagedList.fixedActionMessage : nil) {
                    if source.owns(sessionSourceID), let controller {
                        BulkPhotoActionControls(
                            runner: controller.bulkPhotoActions, count: pagedList.decisionCount,
                            isAvailable: { controller.isBulkBackUpAgainAvailable },
                            prepare: { await controller.prepareBackUpAgain() },
                            start: { controller.startBackUpAgain($0) }
                        )
                        .id(ObjectIdentifier(controller))
                    } else if source.owns(sessionSourceID), case .album(let albumSync, let albumID) = source {
                        BulkPhotoActionControls(
                            runner: albumSync.bulkPhotoActions, action: .restore, count: pagedList.decisionCount,
                            isAvailable: { albumSync.isBulkRestoreAvailable(albumID: albumID) },
                            ownsActivity: { albumSync.bulkRestoreAlbumID == albumID },
                            prepare: { await albumSync.prepareRestore(albumID: albumID) },
                            start: { albumSync.startRestore($0, albumID: albumID) }
                        )
                        .id(sourceID)
                    }
                }
                // One container frame that starts at the bar background; the inner elements keep their identifiers.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("backup.problemList.actionArea")
            }
            .mobileNavigationTitle(
                controller == nil
                    ? AlbumSyncController.SelectedAlbum.localizedProblemSheetTitle(for: items)
                    : L10n.string("backup.failed_sheet_title")
            )
            .toolbar {
                ProminentToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Label(L10n.string("backup.failed_sheet_done"), systemImage: "checkmark").textBarItem()
                    }
                }
                .mobileVisibilityPriority(.high)
                if let controller, items.offersUserRetry {
                    ToolbarItem(placement: .confirmationAction) {
                        RetryButton(.system) {
                            Task {
                                await controller.retryUserResolvableWork()
                                dismiss()
                            }
                        }
                        .accessibilityIdentifier("backup.retryUserResolvable.sheet")
                    }
                }
            }
        }
        .confirmationDialog(
            deletionItem.map(isAlbumRestore) == true
                ? L10n.string("contextmenu.restore") : L10n.string("backup.issue_deleted_elsewhere"),
            isPresented: Binding(
                get: { deletionItem != nil }, set: { if !$0 { deletionItem = nil } }),
            titleVisibility: .visible
        ) {
            if let deletionItem { deletionActions(for: deletionItem, place: "dialog") }
            Button(L10n.string("action.cancel"), role: .cancel) { deletionItem = nil }
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .task(id: source.followKey(for: pagedList)) {
            await source.follow(pagedList, madeFor: sessionSourceID)
        }
        .onAppear { prepareSession() }
        .onChange(of: sourceID) { _, _ in prepareSession() }
        .backupProblemPreviews(previews)
        .onDisappear {
            personReadTask?.cancel()
            let session = pagedList
            Task { await session.shutdown() }
        }
    }

    #if DEBUG
        /// The smoke test jumps through the same pager instead of synthesizing thousands of scroll gestures.
        private struct PagingFixtureDriver: ViewModifier {
            let session: BackupProblemListSession

            private var isRequested: Bool {
                MobileUITestLaunch.isRequested
                    && ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesProblemListSmoke")
            }

            func body(content: Content) -> some View {
                if isRequested {
                    ScrollViewReader { scroll in
                        content
                            .accessibilityIdentifier("backup.problemList.fixture")
                            .accessibilityValue(Text(verbatim: "loaded=\(session.rows.count);total=\(session.total)"))
                            .task(id: session.total) {
                                await session.waitUntilIdle()
                                while !Task.isCancelled, session.rows.count < session.total {
                                    let previousCount = session.rows.count
                                    session.requestNextPage()
                                    await session.waitUntilIdle()
                                    guard session.rows.count > previousCount else { return }
                                }
                                guard !Task.isCancelled, session.rows.count == session.total else { return }
                                let filename =
                                    session.total == 5_000
                                    ? "Deleted 0250 fixture.heic" : "Deleted 5000 fixture.heic"
                                guard let row = session.rows.first(where: { $0.item.filename == filename }) else {
                                    return
                                }
                                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                                guard !Task.isCancelled else { return }
                                scroll.scrollTo(row.id, anchor: .top)
                            }
                    }
                } else {
                    content
                }
            }
        }
    #endif

    /// The album list also stores `remoteDeletion` rows; there the one action is Restore.
    private func isAlbumRestore(_ item: BackupFailedItem) -> Bool {
        if case .album = source { item.issue == .remoteDeletion } else { false }
    }

    /// A full swipe runs the first action. A photo that ended deleted in Proton offers only Back Up Again, which needs
    /// its dialog or a deliberate tap on the button.
    private func fullSwipeIsSafe(_ item: BackupFailedItem) -> Bool {
        guard case .backup = source else { return true }
        return !offersDecision(item) || item.offersKeepDeleted
    }

    private func offersDecision(_ item: BackupFailedItem) -> Bool {
        switch source {
        case .backup: item.offersBackUpAgain
        case .album: item.issue == .remoteDeletion
        }
    }

    @ViewBuilder
    /// `place` keeps the identifiers of the dialog, swipe, and menu copies of the actions distinct.
    private func deletionActions(for item: BackupFailedItem, place: String) -> some View {
        if let controller {
            if item.offersKeepDeleted {
                Button(L10n.string("backup.keep_deleted")) {
                    pagedList.resolveDecision(item) { controller.keepDeleted(item) }
                    refreshAfterDecision()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("backup.keepDeleted.\(place)")
            }
            Button(L10n.string("backup.back_up_again")) {
                pagedList.resolveDecision(item) { controller.backUpAgain(item) }
                refreshAfterDecision()
            }
            .accessibilityIdentifier("backup.backUpAgain.\(place)")
        } else if case .album(let albumSync, let albumID) = source {
            Button(L10n.string("contextmenu.restore")) {
                deletionItem = nil
                personReadTask?.cancel()
                personReadTask = Task { await albumSync.restorePhotoFromProblemList(item, albumID: albumID) }
            }
            .disabled(
                (place != "dialog" && !albumSync.canRestorePhotos(albumID: albumID))
                    || albumSync.bulkPhotoActions.isRunning
            )
            .accessibilityIdentifier("albumsync.restore.\(place)")
        }
    }

    private func refreshAfterDecision() {
        deletionItem = nil
    }
}
