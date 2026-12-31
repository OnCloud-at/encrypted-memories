import DesignSystemCore
import Foundation
import MLSearchCore
import MLSearchFeature
import MediaByteCache
import MemoriesFeature
import PhotoLibraryBackupAdapter
import PhotosCore
import PrivacyFeature
import ProtonDriveBackend
import SwiftUI
import TimelineCore
import UIKit

/// A Settings page that a route opens.
enum MobileSettingsPage: Hashable {
    case privacy, smartSearch, about
}

/// Account, library status, cache and sign-out settings for the mobile app.
struct MobileSettingsScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MobileSceneContext.self) private var sceneContext
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var sessionModel: MobileSessionModel
    /// Settings reads lightweight state from the `@Observable` model, so a large timeline snapshot does not
    /// invalidate this screen.
    @Environment(MobileLibraryModel.self) private var libraryModel
    /// Shared Proton account info populated by the backend's account-data cache.
    @State private var account = AccountInfo.shared

    @State private var cacheSize: Int64 = 0
    @State private var storagePressure: LibraryStoragePressure = .normal
    @State private var isClearingCache = false
    @State private var confirmSignOut = false
    @State private var confirmClearCache = false
    let showsDismissButton: Bool

    init(showsDismissButton: Bool = false) {
        self.showsDismissButton = showsDismissButton
    }

    var body: some View {
        @Bindable var sceneContext = sceneContext
        NavigationStack(path: $sceneContext.settingsPath) {
            List {
                ForEach(SettingsArea.allCases, id: \.self, content: section)
            }
            .mobileNavigationTitle(String(localized: "tab.settings"))
            .observesStoragePressure($storagePressure)
            .toolbar {
                if showsDismissButton {
                    ProminentToolbarItem(placement: .confirmationAction) {
                        Button {
                            dismiss()
                        } label: {
                            Label(L10n.string("action.done"), systemImage: "checkmark").textBarItem()
                        }
                    }
                    .mobileVisibilityPriority(.high)
                }
            }
            .task(id: CacheSizeObservation(scenePhase: scenePhase, caches: libraryModel.diskCaches)) {
                guard scenePhase == .active else { return }
                await libraryModel.diskCaches.followDiskChanges { await refreshCacheSize() }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await refreshAccountInfo()
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(300))
                    } catch {
                        return
                    }
                    await refreshAccountInfo()
                }
            }
            .signOutConfirmation(isPresented: $confirmSignOut) { sessionModel.signOut() }
            .alert(
                String(localized: "settings.clear_cache_title"),
                isPresented: $confirmClearCache
            ) {
                Button(String(localized: "settings.clear_cache"), role: .destructive) { clearCache() }
                Button(L10n.string("action.cancel"), role: .cancel) {}
            } message: {
                Text(L10n.string("settings.clear_cache_message"))
            }
            .navigationDestination(for: MobileSettingsPage.self) { page in
                switch page {
                case .privacy:
                    Form { PrivacySettingsContent(gate: MobileAppProtection.gate) }
                        .navigationTitle(L10n.string("settings.privacy_tab"))
                case .about:
                    MobileAboutScreen()
                case .smartSearch:
                    if let smartSearch = libraryModel.smartSearch {
                        List { SmartSearchSettingsSection(controller: smartSearch) }
                            .mobileNavigationTitle(MLSmartSearchPresentation.productName)
                    }
                }
            }
        }
        .onAppear { sceneContext.settingsVisible = true }
        .onDisappear { sceneContext.settingsVisible = false }
    }

    // MARK: - Sections

    @ViewBuilder private func section(_ area: SettingsArea) -> some View {
        switch area {
        case .account:
            SettingsAccountSection(
                email: account.primaryEmail, used: account.driveUsedSpaceBytes, maximum: account.driveMaxSpaceBytes)
            signOutSection
        case .support:
            Section {
                NavigationLink {
                    MobileTipJarScreen()
                } label: {
                    Label(area.title, systemImage: area.symbol)
                }
                .accessibilityIdentifier("settings.support")
            }
        case .backup:
            backupSection
        case .library:
            cacheSection
        case .smartSearch:
            if let smartSearch = libraryModel.smartSearch {
                Section {
                    NavigationLink(value: MobileSettingsPage.smartSearch) {
                        LabeledContent {
                            Text(onOffSummary(smartSearch.snapshot.isEnabled))
                                .foregroundStyle(ProtonColor.textWeak)
                        } label: {
                            Label(area.title, systemImage: area.symbol)
                        }
                    }
                }
            }
        case .privacy:
            Section {
                NavigationLink(value: MobileSettingsPage.privacy) { Label(area.title, systemImage: area.symbol) }
            }
        case .about:
            Section {
                NavigationLink(value: MobileSettingsPage.about) {
                    Label(area.title, systemImage: area.symbol)
                }
                .accessibilityIdentifier("settings.about")
            }
        }
    }

    @ViewBuilder private var backupSection: some View {
        if libraryModel.photoBackup != nil || libraryModel.albumSync != nil {
            Section {
                if let photoBackup = libraryModel.photoBackup {
                    NavigationLink {
                        MobileBackupScreen(
                            controller: photoBackup, uploadCoordinator: libraryModel.facade?.uploadCoordinator)
                    } label: {
                        MobileBackupSettingsLabel(controller: photoBackup)
                    }
                }
                if let albumSync = libraryModel.albumSync {
                    NavigationLink {
                        MobileAlbumSyncScreen(controller: albumSync)
                    } label: {
                        LabeledContent {
                            Text(albumSyncSummary(albumSync))
                                .foregroundStyle(ProtonColor.textWeak)
                        } label: {
                            Label(
                                String(localized: "settings.albumsync_title"), systemImage: "rectangle.stack.badge.plus"
                            )
                        }
                        .accessibilityIdentifier("albumsync.settings")
                    }
                }
            }
        }
    }

    private func onOffSummary(_ isOn: Bool) -> String {
        isOn ? L10n.string("settings.summary_on") : L10n.string("settings.summary_off")
    }

    private func albumSyncSummary(_ albumSync: AlbumSyncController) -> String {
        if !albumSync.isAvailable {
            return L10n.string("settings.summary_unavailable")
        }
        if albumSync.selectedAlbums.isEmpty {
            return onOffSummary(false)
        }
        return String(localized: "settings.albumsync_summary \(albumSync.selectedAlbums.count)")
    }

    /// Size of the encrypted caches on disk and the clear action.
    @ViewBuilder private var cacheSection: some View {
        Section {
            if let hiddenMemories = libraryModel.onThisDayHiddenMemories.memories(for: libraryModel.onThisDayAccount) {
                NavigationLink {
                    OnThisDayHiddenMemoriesView(
                        memories: hiddenMemories, thumbnails: libraryModel.thumbnailFeed?.feedCore
                    )
                    .navigationTitle(L10n.string("onthisday.title"))
                } label: {
                    OnThisDayHiddenMemoriesLabel(memories: hiddenMemories)
                }
                .accessibilityIdentifier("onThisDay.settings")
            }
            LabeledContent(String(localized: "settings.cache_size")) {
                Text(L10n.fileSize(cacheSize))
                    .monospacedDigit()
                    .foregroundStyle(ProtonColor.textWeak)
            }
            Button(role: .destructive) {
                confirmClearCache = true
            } label: {
                HStack {
                    Text(String(localized: "settings.clear_cache"))
                    Spacer()
                    if isClearingCache { ProgressSpinner() }
                }
            }
            .disabled(isClearingCache)
        } header: {
            Text(SettingsArea.library.title)
        } footer: {
            if storagePressure != .normal {
                Text(L10n.string("settings.storage_pressure"))
            }
        }
    }

    @ViewBuilder private var signOutSection: some View {
        Section {
            Button(role: .destructive) {
                confirmSignOut = true
            } label: {
                Label(L10n.string("settings.sign_out"), systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
    }

    // MARK: - Actions

    private func refreshAccountInfo() async {
        await ProtonAccountInfoRequestCause.visibleSettings.run {
            await libraryModel.refreshAccountInfo()
        }
    }

    private func refreshCacheSize() async {
        cacheSize = await libraryModel.diskCaches.diskSizeBytesWithBlocks()
    }

    private func clearCache() {
        isClearingCache = true
        let clear = libraryModel.clearCache()
        Task {
            await clear.value
            await refreshCacheSize()
            isClearingCache = false
        }
    }
}

/// Restarts the cache-size observation when the scene becomes active or the account reload replaces the cache.
private struct CacheSizeObservation: Equatable {
    let scenePhase: ScenePhase
    let caches: ThumbnailCacheGroup
}

private struct MobileTipJarScreen: View {
    var body: some View {
        List {
            Section {
                TipJarView()
            } footer: {
                Text(L10n.string("settings.tip_jar_footer"))
            }
        }
        .mobileNavigationTitle(L10n.string("settings.tip_jar_title"))
    }
}

private struct MobileAboutScreen: View {
    private static let appIcon: Image? = {
        let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        guard let name = (primary?["CFBundleIconFiles"] as? [String])?.first else { return nil }
        return UIImage(named: name).map(Image.init(uiImage:))
    }()

    @State private var supportExport: MobileSharePayload?

    var body: some View {
        Form {
            SettingsAboutSections(icon: Self.appIcon) { data in
                guard let url = await MobileMediaExporter.exportSupportReport(data) else { return .failed }
                supportExport = MobileSharePayload(urls: [url])
                return .delivered
            }
        }
        .mobileNavigationTitle(SettingsArea.about.title)
        .mobileSharePresentation(payload: $supportExport)
    }
}
