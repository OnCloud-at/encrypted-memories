import AppRouteIntents
import DesignSystemCore
import DesignSystemUIKitAdapter
import Foundation
import GridCore
import LibraryRuntimeAppleAdapter
import MLSearchBackgroundAppleAdapter
import MLSearchCore
import MLSearchFeature
import MapUIKitAdapter
import MemoriesFeature
import Metal
import PhotoLibraryBackupAdapter
import PhotoViewerUIKitAdapter
import PhotosCore
import PrivacyFeature
import SwiftUI
import TimelineCore
import TimelineUIKitAdapter
import UIKit
import UploadCore
import os

@main
struct EncryptedMemoriesMobileApp: App {
    private let metal3Supported: Bool

    init() {
        RequestTraceClock.start()
        _ = IntroductionLaunch.history
        if let domain = Bundle.main.bundleIdentifier {
            BackupLocalDataPurge.prepareRequestedResetForLaunch(persistentDomainName: domain)
        }
        if BackupLocalDataPurge.isPurgePending() {
            PhotoBackupBackgroundCoordinator.shared.backupStopped()
            AppleSmartSearchBackgroundCoordinator.shared.stop()
        }
        let metal3Supported = MobileMetal3Runtime.isSupported()
        self.metal3Supported = metal3Supported
        MobileBuildProvenanceLog.noteCurrentBuild()
        VideoAudioSessionAdapter.install()
        guard metal3Supported else { return }

        _ = MobileAppLockCenter.shared

        AppleLibraryRuntimeAdapter.shared.install()
        AppleMetricKitCollector.shared.install()
        // A background launch may connect no scene; its windows start the account through this one start.
        BackgroundLaunchAccountStart.shared.install { MobileAccountRuntime.shared.start() }
        PhotoBackupBackgroundCoordinator.shared.register()
        AppleSmartSearchBackgroundCoordinator.shared.register()
    }

    var body: some Scene {
        WindowGroup {
            if metal3Supported {
                MobileSupportedAppRoot()
            } else {
                ZStack {
                    ProtonColor.backgroundNorm.ignoresSafeArea()
                    MobileUnsupportedDeviceView()
                }
            }
        }
        .commands {
            MobileNavigationCommands()
        }
    }

    /// One shared reference for the BG task handler - the handler outlives any scene, so it must
    /// not capture SwiftUI-owned state. Set by `MobileLibraryModel` when the account is ready.
    @MainActor
    static func currentPhotoBackup() -> PhotoLibraryBackupController? {
        PhotoLibraryBackupSharedRef.shared.controller
    }
}

/// One window scene's root after the physical device passes the Metal 3 capability gate.
///
/// The account (session, library, backup, ML, caches) is process-wide and owned by `MobileAccountRuntime`.
/// This root attaches the scene to it and owns only scene state: the window anchor for presentations and
/// the celebration overlay of this window. Several iPad windows therefore share one account runtime while
/// keeping independent navigation, search, selection, scroll and viewer state.
private struct MobileSupportedAppRoot: View {
    private let runtime = MobileAccountRuntime.shared
    @State private var sceneContext = MobileSceneContext()
    @State private var confettiMotion = MobileConfettiMotion.shared
    @State private var tipJarCelebration = TipJarCelebrationCoordinator.shared
    @AppStorage(AppSettingsKey.blurAppPreview) private var blurAppPreview = AppSettingsDefault.blurAppPreview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// This window's On This Day follows the account and its shown library model.
    private var onThisDayInputID: String {
        OnThisDayAccountBinding.inputID(
            timeline: runtime.libraryModel.onThisDayTimeline, account: runtime.libraryModel.onThisDayAccount)
    }

    var body: some View {
        MobileRootView()
            .environmentObject(runtime.sessionModel)
            .environment(runtime.libraryModel)
            .environment(sceneContext)
            .protectedContent(
                isCovered: ProtectedScopeCoverage(
                    gate: MobileAppProtection.gate, isActive: scenePhase == .active
                ).isCovered
            )
            .mobileSceneWindowAnchor(sceneContext)
            .task(id: onThisDayInputID) {
                sceneContext.onThisDay.follow(
                    timeline: runtime.libraryModel.onThisDayTimeline, account: runtime.libraryModel.onThisDayAccount)
            }
            .onAppear {
                sceneContext.onWindowChange = { window in
                    if let window {
                        MobileAppLockCenter.shared.register(window: window)
                        MobilePrivacyPreviewShieldCenter.shared.register(window: window)
                    }
                }
                if let window = sceneContext.window { MobileAppLockCenter.shared.register(window: window) }
                updatePrivacyPreviewShield()
            }
            .onChange(of: scenePhase) { _, _ in updatePrivacyPreviewShield() }
            .onChange(of: blurAppPreview) { _, _ in updatePrivacyPreviewShield() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                AppRoutes.inbox.foregroundVisitEnded()
            }
            // A link opens in the window that receives it. Every open window accepts links and the active one
            // prefers them, so SwiftUI never creates a new window for a link.
            .onOpenURL { url in AppRoutes.receive(url, for: .window(sceneContext.id)) }
            .handlesExternalEvents(preferring: scenePhase == .active ? ["*"] : [], allowing: ["*"])
            .background {
                TipJarCelebrationWindowOverlay(horizontalBias: confettiMotion.horizontalBias)
            }
            .task {
                runtime.start()
            }
            #if DEBUG
                .task {
                    await MobileUITestLaunch.installFixtureIfRequested(into: runtime)
                }
                .preferredColorScheme(MobileUITestLaunch.preferredColorScheme)
            #endif
            .task {
                await TipJarTransactionProcessor.shared.start()
            }
            .onChange(of: tipJarCelebration.activeCelebration?.id) { _, celebrationID in
                if celebrationID == nil || reduceMotion {
                    confettiMotion.stop()
                } else {
                    confettiMotion.start()
                }
            }
            .onChange(of: reduceMotion) { _, isReduced in
                if isReduced {
                    confettiMotion.stop()
                } else if tipJarCelebration.activeCelebration != nil {
                    confettiMotion.start()
                }
            }
            .onDisappear {
                confettiMotion.stop()
                sceneContext.onWindowChange = nil
                AppRoutes.inbox.windowClosed(sceneContext.id)
            }
    }

    private func updatePrivacyPreviewShield() {
        if let window = sceneContext.window { MobilePrivacyPreviewShieldCenter.shared.register(window: window) }
        MobilePrivacyPreviewShieldCenter.shared.refreshAll(enabled: blurAppPreview)
    }
}

private enum MobileBuildProvenanceLog {
    private static let logger = Logger(subsystem: "at.oncloud.encryptedmemories", category: "BuildProvenance")

    static func noteCurrentBuild(bundle: Bundle = .main) {
        #if DEBUG
            let commit = bundle.object(forInfoDictionaryKey: AppBuildInfo.buildCommitInfoKey) as? String ?? "unknown"
            let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
            logger.notice("[BuildProvenance] commit=\(commit, privacy: .public) build=\(build, privacy: .public)")
        #endif
    }
}

/// Top-level mobile routes. The system adapts the tab shell to the available window size without duplicating
/// feature screens or Core logic.
enum MobileTab: CaseIterable, Hashable, Identifiable {
    case photos, collections, map, search

    var id: Self { self }

    var name: String {
        switch self {
        case .photos: "photos"
        case .collections: "collections"
        case .map: "map"
        case .search: "search"
        }
    }

    var title: String {
        switch self {
        case .photos: L10n.string("library.title")
        case .collections: String(localized: "tab.collections")
        case .map: PhotoFilter.map.title
        case .search: String(localized: "tab.search")
        }
    }

    var systemImage: String {
        switch self {
        case .photos: "photo.on.rectangle.angled"
        case .collections: "square.stack"
        case .map: "map"
        case .search: "magnifyingglass"
        }
    }
}

/// Low-noise `[UIHitch]` tab-transition log (state-change only), same subsystem/category as the grid host's
/// `[UIHitch]` lines so one `log stream` filtered to that category shows tab changes AND grid frame stalls.
enum MobileTabActivityLog {
    private static let logger = Logger(subsystem: "at.oncloud.encryptedmemories", category: "UIHitch")
    static func note(tab: MobileTab) {
        logger.notice("[UIHitch] event=tab tab=\(tab.name, privacy: .public)")
    }
}

/// Selects the top-level presentation: unsupported GPU shows a capability message, signed-out users see login,
/// and signed-in users enter the app.
enum MobileRootPresentation: Equatable {
    case unsupportedDevice
    case restoringSession
    case signedOut
    case signedIn

    static func resolve(
        metalSupported: Bool,
        isCheckingSession: Bool,
        hasSession: Bool
    ) -> Self {
        guard metalSupported else { return .unsupportedDevice }
        if isCheckingSession { return .restoringSession }
        return hasSession ? .signedIn : .signedOut
    }

    /// The account state for links and Shortcuts actions: they wait while the saved session is restored and are
    /// dropped without a usable account, including while a sign-out runs or its cleanup failed.
    func routeSession(isSigningOut: Bool) -> AppRouteSessionState {
        if isSigningOut { return .signedOut }
        return switch self {
        case .restoringSession: .restoring
        case .signedIn: .usable
        case .signedOut, .unsupportedDevice: .signedOut
        }
    }
}

enum MobileSignOutCleanupPresentation: Equatable {
    case hidden
    case working
    case failed

    static func resolve(isSigningOut: Bool, cleanupFailed: Bool) -> Self {
        if cleanupFailed { return .failed }
        return isSigningOut ? .working : .hidden
    }
}

private struct MobileRootView: View {
    @EnvironmentObject private var sessionModel: MobileSessionModel
    @Environment(MobileLibraryModel.self) private var libraryModel

    private var presentation: MobileRootPresentation {
        MobileRootPresentation.resolve(
            // `EncryptedMemoriesMobileApp` gates this root before it is created.
            metalSupported: true,
            isCheckingSession: sessionModel.isCheckingSession,
            hasSession: sessionModel.session != nil
        )
    }

    private var isSigningOut: Bool {
        sessionModel.isSigningOut || libraryModel.isSigningOut
    }

    var body: some View {
        ZStack {
            ProtonColor.backgroundNorm.ignoresSafeArea()

            switch presentation {
            case .unsupportedDevice:
                MobileUnsupportedDeviceView()
            case .restoringSession:
                MobileLibraryLoadingView(
                    isPresented: true,
                    accessibilityLabel: L10n.string("auth.checking_session"),
                    activityMessage: "\(L10n.string("library.title_activity")) …",
                    activityState: .working
                )
            case .signedOut:
                MobileLoginView()
            case .signedIn:
                MobileMainTabView()
                    .id(libraryModel.scopePresentationRevision)
            }
        }
        .overlay {
            switch MobileSignOutCleanupPresentation.resolve(
                isSigningOut: isSigningOut,
                cleanupFailed: libraryModel.signOutCleanupFailed
            ) {
            case .hidden:
                EmptyView()
            case .working:
                MobileLibraryLoadingView(
                    isPresented: true,
                    accessibilityLabel: L10n.string("auth.signing_out"),
                    activityMessage: L10n.string("auth.signing_out"),
                    activityState: .working
                )
            case .failed:
                MobileSignOutFailureView(onRetry: libraryModel.retrySignOutCleanup)
            }
        }
        .onChange(
            of: presentation.routeSession(isSigningOut: isSigningOut || libraryModel.signOutCleanupFailed),
            initial: true
        ) { _, session in
            AppRoutes.inbox.update(session: session)
        }
    }
}

/// Shared tab hierarchy; the system adapts its presentation for iPhone and iPad.
private struct MobileMainTabView: View {
    @Environment(MobileLibraryModel.self) private var libraryModel
    @AppStorage(AppSettingsKey.mapAndPlacesEnabled) private var mapAndPlacesEnabled =
        AppSettingsDefault.mapAndPlacesEnabled
    @Environment(MobileSceneContext.self) private var sceneContext
    @State private var selection: MobileTab = .photos
    @State private var searchFocusRequested = false
    /// The routes pushed in the Collections tab, so a link can open one.
    @State private var collectionsPath: [PhotoFilter] = []
    @State private var mapClusterPresentation: MobileMapClusterPresentation?
    @Environment(\.scenePhase) private var scenePhase
    @State private var searchText = ""
    @State private var searchHold = LibraryRuntimeActivityHold(.search)
    @State private var networkMonitor = NetworkMonitor.shared
    @Namespace private var libraryActivityTransition
    /// Viewer presentation lives above the adaptive shell so a live iPad resize cannot dismiss open media.
    @State private var viewerRouter = MobileViewerRouter()

    /// Covers navigation chrome until the initial library surface is ready.
    private var showsLibraryLoadingCover: Bool {
        guard libraryModel.loadState.isLoading else { return false }
        return networkMonitor.isOnline || !libraryModel.items.isEmpty
    }

    private var suggestionsRevision: String {
        SmartSearchDiscoveryScheduler.revisionKey(
            timelineRevision: libraryModel.timelineRevision, favoriteUIDs: libraryModel.favoriteUIDs,
            smartSearch: libraryModel.smartSearch,
            placeRevision: mapAndPlacesEnabled ? libraryModel.locationIndex.placeRevision : nil,
            inventoryAuthorityRevision: libraryModel.primaryInventoryAuthorityRevision
        ) + "|librarySettled:\(libraryModel.allowsAutomaticSuggestionRefresh)"
            + "|cacheContentSettled:\(libraryModel.allowsSuggestionCacheRestore)"
            + "|firstPaintSettled:\(libraryModel.allowsFirstPaintSuggestions)"
            + "|mapAndPlaces:\(mapAndPlacesEnabled)"
    }

    private func updateSearchActivity() {
        searchHold.updateSearch(text: searchText, isShown: selection == .search, sceneIsActive: scenePhase == .active)
    }

    /// Opens a pending link or Shortcuts route in this window once the shared gate allows it. Sheets, alerts and
    /// covers are presented view controllers; the gate is checked again until the route opens or another
    /// window takes it. While App Lock closes the app, the wait ends when the app opens instead of asking again on
    /// a timer.
    private func openPendingRoute() async {
        while let pending = AppRoutes.inbox.pending, !Task.isCancelled {
            // A link that another window received is that window's to open.
            if case .window(let target) = pending.target, target != sceneContext.id { return }
            let blockedByAppLock = !MobileAppProtection.gate.admits(.app)
            // While Settings is the one presentation, the privacy settings open in it instead of after it closes.
            let settingsTakesRoute = pending.route == .privacySettings && sceneContext.presentsOnlySettings
            let route = AppRoutes.inbox.open(
                window: sceneContext.id,
                isActiveWindow: scenePhase == .active && sceneContext.window?.isKeyWindow == true,
                // On This Day of this window must exist before its route opens, so the route is never lost.
                libraryReady: !libraryModel.loadState.isLoading && !libraryModel.isRecoveringScope
                    && (sceneContext.onThisDay.model != nil || libraryModel.onThisDayAccount == nil),
                presentationBlocked: viewerRouter.presentation != nil
                    || (sceneContext.presentsOverContent && !settingsTakesRoute)
                    || blockedByAppLock
                    || (libraryModel.backend != nil && IntroductionLaunch.releaseTakesPriority)
            )
            if let route {
                show(route)
                return
            }
            if blockedByAppLock {
                await MobileAppProtection.gate.waitUntilAdmitted(.app)
            } else {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func show(_ route: AppRoute) {
        switch route {
        case .library:
            selection = .photos
        case .onThisDay, .onThisDayPhoto:
            selection = .photos
            // The library screen ends selection mode and a filter first, then shows the area.
            sceneContext.onThisDay.model?.open(for: route)
        case .collection(let tag):
            selection = .collections
            collectionsPath = [.tag(tag)]
        case .privacySettings:
            // Settings opens on its privacy page over the tab this window shows.
            sceneContext.settingsPath = [.privacy]
            sceneContext.settingsPresented = true
        }
    }

    private var loadingActivityMessage: String {
        networkMonitor.isOnline
            ? "\(L10n.string("library.title_activity")) …"
            : L10n.string("library.title_offline")
    }

    private var loadingActivityState: LibraryActivityBannerState {
        networkMonitor.isOnline ? .working : .offline
    }

    var body: some View {
        @Bindable var sceneContext = sceneContext
        let shell = MobileAdaptiveTabShell(
            selection: $selection, collectionsPath: $collectionsPath, searchText: $searchText,
            mapClusterPresentation: $mapClusterPresentation,
            searchFocusRequested: $searchFocusRequested,
            mapAndPlacesEnabled: mapAndPlacesEnabled
        )
        shell.environment(viewerRouter)
            .task(id: AppRoutes.inbox.pending) { await openPendingRoute() }
            .task(id: suggestionsRevision) {
                updateSearchActivity()
                libraryModel.searchSuggestions.update(
                    sections: libraryModel.sections, timelineRevision: libraryModel.timelineRevision,
                    favoriteUIDs: libraryModel.favoriteUIDs,
                    coordinates: MapAndPlacesPolicy.suggestionCoordinates(
                        libraryModel.locationIndex.coordinates, enabled: mapAndPlacesEnabled),
                    smartSearch: libraryModel.smartSearch,
                    libraryIsSettled: libraryModel.allowsAutomaticSuggestionRefresh,
                    cacheContentIsSettled: libraryModel.allowsSuggestionCacheRestore,
                    firstPaintIsSettled: libraryModel.allowsFirstPaintSuggestions,
                    inventoryAuthority: libraryModel.primaryInventoryAuthority,
                    inventoryAuthorityRevision: libraryModel.primaryInventoryAuthorityRevision,
                    placeRevision: mapAndPlacesEnabled ? libraryModel.locationIndex.placeRevision : nil,
                    locationEvidence: mapAndPlacesEnabled ? libraryModel.locationIndex.placeEvidence() : nil,
                    previewWarmer: libraryModel.thumbnailFeed.map { feed -> SmartSearchDiscoveryModel.PreviewWarmer in
                        { await feed.warmCachedImages($0) }
                    }
                )
            }
            .onChange(of: selection, initial: true) { _, _ in updateSearchActivity() }
            .onChange(of: mapAndPlacesEnabled) { _, enabled in
                if enabled {
                    libraryModel.resumeMapAndPlaces()
                } else {
                    if selection == .map { selection = .photos }
                    mapClusterPresentation = nil
                    libraryModel.pauseMapAndPlaces()
                    Task { await NativePlaceNameResolver.shared.cancelPending() }
                }
            }
            .onChange(of: scenePhase) { _, _ in updateSearchActivity() }
            .onChange(of: searchText) { _, _ in updateSearchActivity() }
            .onDisappear { searchHold.end() }
            .overlay {
                MobileLibraryLoadingView(
                    isPresented: showsLibraryLoadingCover,
                    activityMessage: loadingActivityMessage,
                    activityState: loadingActivityState
                )
            }
            // Above the tab bar, so an undo stays reachable on every tab.
            .overlay {
                UndoNoticeOverlay(
                    notice: Binding(get: { libraryModel.undoNotice }, set: { libraryModel.undoNotice = $0 }),
                    bottomPadding: 72
                )
            }
            .libraryActivityTransition(
                namespace: libraryActivityTransition,
                loadingCoverPresented: showsLibraryLoadingCover
            )
            // Keyboard and menu commands target the focused window; each window publishes its own tab state.
            .focusedSceneValue(
                \.mobileSceneCommands,
                MobileSceneCommandTarget(
                    selectTab: { tab in
                        guard MobileAppProtection.gate.admits(.app) else { return }
                        if tab != .map || mapAndPlacesEnabled { selection = tab }
                    },
                    find: {
                        guard MobileAppProtection.gate.admits(.app) else { return }
                        searchFocusRequested = true
                        selection = .search
                    },
                    openSettings: {
                        guard MobileAppProtection.gate.admits(.app) else { return }
                        sceneContext.settingsPresented = true
                    }
                )
            )
            .modifier(
                ReleaseIntroductionSheet(
                    ready: libraryModel.backend != nil && !libraryModel.isRecoveringScope,
                    smartSearch: { libraryModel.smartSearch },
                    backup: libraryModel.photoBackup)
            )
            // Settings is a scene-level presentation so the toolbar button and the command open it over any tab.
            // Settings opens on its first page again, unless a route opened Settings again while it closed.
            .sheet(
                isPresented: $sceneContext.settingsPresented,
                onDismiss: { if !sceneContext.settingsPresented { sceneContext.settingsPath = [] } }
            ) {
                MobileSettingsScreen(showsDismissButton: true)
            }
            .fullScreenCover(
                item: Binding(
                    get: { viewerRouter.presentation },
                    set: { viewerRouter.presentation = $0 }
                )
            ) { presentation in
                MobilePhotoViewer(
                    items: presentation.items,
                    startIndex: presentation.index,
                    context: presentation.context,
                    libraryModel: libraryModel,
                    viewerRouter: viewerRouter,
                    showsInfoInitially: presentation.showsInfoInitially,
                    followsLibraryReplacements: presentation.followsLibraryReplacements,
                    duplicateGroup: presentation.duplicateGroup,
                    openPerson: { person in
                        viewerRouter.presentation = nil
                        collectionsPath = [.people, .person(person.rawValue)]
                        selection = .collections
                    }
                )
            }
            // A revert that failed after its viewer closed. The alert waits until no viewer is up, because an alert
            // under a presented cover cannot show.
            .revertToOriginalFailedAlert(
                isPresented: viewerRouter.revertFailedAfterViewerClosed && viewerRouter.presentation == nil
            ) { viewerRouter.clearRevertFailure() }
            .onChange(of: networkMonitor.didRecentlyRestoreConnection) { _, restored in
                guard restored else { return }
                libraryModel.refreshLibrarySources()
            }
            // The brand tint sits outside the Settings sheet and viewer cover, so their content inherits it through
            // the SwiftUI environment. A tint set only inside the tab shell does not reach them when built with the
            // Xcode 27.0 SDK: Settings icons fell back to system blue.
            .tint(ProtonColor.primary)
    }
}

private struct MobileAdaptiveTabShell: View {
    @Binding var selection: MobileTab
    @Binding var collectionsPath: [PhotoFilter]
    @Binding var searchText: String
    @Binding var mapClusterPresentation: MobileMapClusterPresentation?
    @Binding var searchFocusRequested: Bool
    let mapAndPlacesEnabled: Bool
    /// Bumped when the already-active Photos tab is retapped, so the timeline scrolls to the newest photos.
    @State private var photosScrollSignal = 0
    @State private var mapResetSignal = 0
    @State private var searchScope: MLSearchScope = .all

    /// A custom selection binding makes a retap of the active tab observable.
    private var tabSelection: Binding<MobileTab> {
        Binding {
            selection
        } set: { newValue in
            if newValue == selection {
                switch newValue {
                case .photos: photosScrollSignal &+= 1
                case .map where mapClusterPresentation == nil: mapResetSignal &+= 1
                case .collections:
                    // The system closes the pages of a retapped tab. With the old path they can come back at once.
                    collectionsPath = []
                default: break
                }
            }
            selection = newValue
        }
    }

    var body: some View {
        TabView(selection: tabSelection) {
            Tab(MobileTab.photos.title, systemImage: MobileTab.photos.systemImage, value: MobileTab.photos) {
                MobileTimelineScreen(
                    surface: .library,
                    isActive: selection == .photos,
                    scrollToLatestSignal: photosScrollSignal
                )
            }
            Tab(
                MobileTab.collections.title, systemImage: MobileTab.collections.systemImage,
                value: MobileTab.collections
            ) {
                MobileCollectionsScreen(path: $collectionsPath)
            }
            if mapAndPlacesEnabled {
                Tab(MobileTab.map.title, systemImage: MobileTab.map.systemImage, value: MobileTab.map) {
                    MobileMapScreen(
                        openingViewResetSignal: mapResetSignal, clusterPresentation: $mapClusterPresentation)
                }
            }
            Tab(value: MobileTab.search, role: .search) {
                MobileSearchTabScreen(
                    isActive: selection == .search,
                    searchFocusRequested: $searchFocusRequested,
                    searchText: $searchText,
                    searchScope: $searchScope
                )
            }
        }
        .tabViewSearchActivation(UIDevice.current.userInterfaceIdiom == .pad ? .automatic : .searchTabSelection)
        // One native container for every width, the Photos-app shell: a bottom tab bar in compact windows, the
        // system's top tab bar with its sidebar toggle in regular iPad windows (and the iPhone Duo inner display).
        // The four routes stay the same in both forms; `TabSection` album lists are not added because album
        // routes are per-scene navigation state, not tabs. The tab bar keeps the default compression: every tab
        // is a navigation-focused browsing surface (HIG: only task-oriented views minimize the tab bar), and the
        // Metal grid is a UIKit scroll view that the SwiftUI minimize behavior does not observe.
        .tabViewStyle(.sidebarAdaptable)
        .tint(ProtonColor.primary)
        .mobileTabBarBackgroundPolicy()
        .onChange(of: selection) { _, tab in
            MobileTabActivityLog.note(tab: tab)
        }
    }
}

/// The semantic search presentation belongs to the search tab's own navigation content. Attaching
/// `.searchable` to the parent `TabView` propagates ordinary top search chrome into the library on iOS 26.
private struct MobileSearchTabScreen: View {
    @Environment(MobileLibraryModel.self) private var libraryModel
    @Environment(\.tabBarPlacement) private var tabBarPlacement
    let isActive: Bool
    @Binding var searchFocusRequested: Bool
    @Binding var searchText: String
    @Binding var searchScope: MLSearchScope
    @State private var history = TimelineSearchHistory()
    @State private var peopleTokens: [PeopleSearchToken] = []
    @State private var peopleSuggestions = PeopleSearchSuggestions()
    @State private var tokenPortrait: (face: StoredFace, image: UIImage)?

    private func selectPerson(_ person: PeopleSearchToken) {
        activeSuggestion = nil
        pendingSavedSuggestion = nil
        peopleTokens = [person]
        searchText = ""
    }
    @FocusState private var isSearchFocused: Bool
    /// Structured suggestions that were selected from the landing, keyed by their title in the history.
    @State private var historySuggestions: [String: TimelineSearchSuggestion] = [:]
    @State private var recentRepresentatives: [String: PhotoUID] = [:]
    @State private var activeSuggestion: TimelineSearchSuggestion?
    /// A saved row that was selected before its result set existed. Its title runs as text until then.
    @State private var pendingSavedSuggestion: SmartSearchDiscoveryScheduler.SavedSelection?
    private var discovery: SmartSearchDiscoveryModel { libraryModel.searchSuggestions.discovery }

    var body: some View {
        let text = MLSmartSearchQueryCoordinator.normalized(searchText)
        let request = PeopleSearchSuggestions.Request(
            text, search: isActive && peopleTokens.isEmpty && !text.isEmpty ? libraryModel.smartSearch : nil)
        let tokenFace = peopleTokens.first?.cover
        MobileTimelineScreen(
            surface: .search,
            isActive: isActive,
            // Issue #944: one shared margin below the scope picker, the grid's standard outer margin.
            scopeBarGap: SquareTileGridEngine.standardOuterMargin,
            searchText: $searchText,
            searchScope: $searchScope,
            searchLanding: MobileSearchLandingContent(
                recents: recents,
                discovery: discovery,
                isUpdatingSuggestions: libraryModel.searchSuggestions.isRefreshing,
                onSelectRecent: selectRecent,
                onSelectSuggestion: select,
                onClearHistory: clearHistory
            ),
            activeSearchSuggestion: activeSuggestion,
            searchPerson: peopleTokens.first?.id,
            clearSearchPerson: { peopleTokens = [] }
        )
        .searchable(
            text: $searchText,
            tokens: $peopleTokens,
            placement: tabBarPlacement == .topBar ? .navigationBarDrawer(displayMode: .always) : .automatic,
            prompt: Text(L10n.string("search.prompt \(L10n.string("library.title"))"))
        ) { person in
            Label {
                Text(person.name)
            } icon: {
                if let tokenPortrait, tokenPortrait.face == person.cover {
                    Image(uiImage: tokenPortrait.image).renderingMode(.original)
                } else {
                    Image(systemName: "person.crop.circle")
                }
            }
        }
        .searchSuggestions {
            if !text.isEmpty, peopleTokens.isEmpty {
                PeopleSearchChoices(
                    peopleSuggestions.matching(searchText, search: libraryModel.smartSearch),
                    thumbnail: libraryModel.peopleThumbnail, select: selectPerson)
            }
        }
        .task(id: request) {
            await peopleSuggestions.follow(request, search: libraryModel.smartSearch)
        }
        .task(id: tokenFace) {
            tokenPortrait = nil
            guard let tokenFace,
                let crop = await PeoplePortrait.image(of: tokenFace, thumbnail: libraryModel.peopleThumbnail)
            else { return }
            let size = CGSize(width: 18, height: 18)
            let bounds = CGRect(origin: .zero, size: size)
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                UIBezierPath(ovalIn: bounds).addClip()
                UIImage(cgImage: crop).draw(in: bounds)
            }
            tokenPortrait = (tokenFace, image)
        }
        .onChange(of: PeopleModel.sourceID(libraryModel.smartSearch)) { oldSource, _ in
            guard oldSource != nil, !peopleTokens.isEmpty else { return }
            peopleTokens = []
            searchText = ""
        }
        .searchFocused($isSearchFocused)
        .onChange(of: isActive && searchFocusRequested, initial: true) { _, shouldFocus in
            guard shouldFocus else { return }
            searchFocusRequested = false
            isSearchFocused = true
        }
        .onChange(of: isActive, initial: true) { _, active in
            if !active {
                isSearchFocused = false
            } else if UIDevice.current.userInterfaceIdiom != .pad, tabBarPlacement == .topBar {
                isSearchFocused = true
            }
        }
        .smartSearchScopes(
            scope: $searchScope,
            availableScopes: libraryModel.smartSearch?.availableSearchScopes ?? [.all],
            isEnabled: libraryModel.smartSearch?.snapshot.isSearchAvailable == true
        )
        .onSubmit(of: .search) { record(searchText) }
        .onChange(of: searchText) { _, text in
            // Editing the text leaves the structured suggestion and returns to ordinary search.
            if let activeSuggestion, !activeSuggestion.owns(searchText: text) {
                self.activeSuggestion = nil
            }
        }
        .task(id: isActive ? savedSelectionRequest : nil) {
            if isActive { await upgradePendingSavedSuggestion() }
        }
        .onChange(of: discovery.hasComputed) { _, _ in rebindActiveSuggestion() }
        .onChange(of: discoveryContent) { _, _ in rebindActiveSuggestion() }
        .onChange(of: libraryModel.primaryInventoryAuthority) { _, _ in rebindActiveSuggestion() }
        .onChange(of: libraryModel.smartSearch?.snapshot) { _, _ in rebindActiveSuggestion() }
        .onChange(of: discovery.settledGeneration) { _, _ in rebindActiveSuggestion() }
        .onChange(of: ObjectIdentifier(discovery)) { _, _ in rebindActiveSuggestion() }
        .task(id: recentRepresentativesRevision) {
            let sections = libraryModel.sections
            let typedQueries = history.queries.prefix(6).filter { historySuggestions[$0] == nil }
            let representatives: [String: PhotoUID] = await Task.detached(priority: .utility) {
                var representatives: [String: PhotoUID] = [:]
                for query in typedQueries {
                    guard !Task.isCancelled else { return [:] }
                    representatives[query] = TimelineSearch.filter(sections, query: query).last?.items.last?.uid
                }
                return representatives
            }.value
            guard !Task.isCancelled else { return }
            recentRepresentatives = representatives
        }
    }

    /// A structured entry is shown through its current, displayable version, which also provides the preview.
    /// While the suggestions are not current it stays visible without a preview and cannot be selected. It is
    /// hidden only when it cannot work. Typed entries are always shown.
    private var recents: [MobileSearchRecentEntry] {
        history.queries.compactMap { query in
            guard let stored = historySuggestions[query] else {
                return MobileSearchRecentEntry(
                    query: query,
                    representativeUID: recentRepresentatives[query],
                    suggestion: nil
                )
            }
            switch discovery.rebind(
                stored, content: discoveryContent, snapshot: libraryModel.smartSearch?.snapshot)
            {
            case .keep(let current):
                return MobileSearchRecentEntry(
                    query: query,
                    representativeUID: current.representativeUID,
                    suggestion: current
                )
            case .pending:
                // The last thumbnail stays while its item still exists. A visual concept shows none: its
                // sensitive gate is not confirmed for the current library.
                let lastRepresentative =
                    stored.kind == .concept
                    ? nil : stored.representativeUID.flatMap { libraryModel.snapshot.index(of: $0) == nil ? nil : $0 }
                return MobileSearchRecentEntry(
                    query: query,
                    representativeUID: lastRepresentative,
                    suggestion: stored,
                    isAvailable: false
                )
            case .drop:
                return nil
            }
        }
    }

    private var discoveryContent: SmartSearchContentIdentity {
        SmartSearchContentIdentity(
            timelineRevision: libraryModel.timelineRevision,
            favoriteUIDs: libraryModel.favoriteUIDs
        )
    }

    /// Keeps a selected suggestion current after a library change, a search availability change or a finished
    /// refresh. A suggestion that can no longer work is left; this clears only its title, never typed text.
    private func rebindActiveSuggestion() {
        guard let activeSuggestion else { return }
        switch discovery.rebind(
            activeSuggestion, content: discoveryContent, snapshot: libraryModel.smartSearch?.snapshot,
            activeFavorites: (libraryModel.sections, libraryModel.favoriteUIDs),
            inventoryIsAuthoritative: libraryModel.primaryInventoryAuthority == .authoritative)
        {
        case .keep(let current):
            if current != activeSuggestion {
                self.activeSuggestion = current
                if current.query != activeSuggestion.query {
                    // The title changed: the old title must not stay as a structured recent entry.
                    historySuggestions[activeSuggestion.query] = nil
                    // The new title can already be in the history. The initializer keeps its first occurrence
                    // only, so the identifiers of the recent entries stay unique.
                    history = TimelineSearchHistory(
                        queries: history.queries.map { $0 == activeSuggestion.query ? current.query : $0 })
                }
                historySuggestions[current.query] = current
                if !current.owns(searchText: searchText) {
                    searchText = current.query
                }
            }
        case .pending:
            break
        case .drop:
            self.activeSuggestion = nil
            // A scope that searches the title as text keeps it: there, the title is an ordinary search.
            if activeSuggestion.owns(searchText: searchText),
                SmartSearchDiscoveryModel.usesSuggestionResults(in: searchScope)
            {
                searchText = ""
            }
        }
    }

    private func select(_ suggestion: TimelineSearchSuggestion) {
        peopleTokens = []
        if !SmartSearchDiscoveryModel.isSavedRow(suggestion) {
            activeSuggestion = suggestion
            historySuggestions[suggestion.query] = suggestion
            pendingSavedSuggestion = nil
        } else {
            // A saved row has no result set yet. Its title runs as text, and the result set takes over as soon as
            // the suggestions are computed or restored.
            activeSuggestion = nil
            pendingSavedSuggestion = libraryModel.searchSuggestions.beginSavedSelection(suggestion)
        }
        searchText = suggestion.query
        record(suggestion.query)
    }

    private var savedSelectionRequest: SmartSearchDiscoveryScheduler.SavedSelectionRequest? {
        libraryModel.searchSuggestions.savedSelectionRequest(
            pendingSavedSuggestion, text: searchText, content: discoveryContent,
            snapshot: libraryModel.smartSearch?.snapshot, scope: searchScope)
    }

    private func upgradePendingSavedSuggestion() async {
        guard let request = savedSelectionRequest else { return }
        let decision = await libraryModel.searchSuggestions.resolveSavedSelection(request)
        guard !Task.isCancelled, request == savedSelectionRequest else { return }
        switch decision {
        case .resolved(let current): select(current)
        case .ended: pendingSavedSuggestion = nil
        case .waiting: break
        }
    }

    private func selectRecent(_ entry: MobileSearchRecentEntry) {
        guard let stored = entry.suggestion else {
            peopleTokens = []
            activeSuggestion = nil
            searchText = entry.query
            record(entry.query)
            return
        }
        // Replay a structured entry only through its current, displayable version. Its title is never run as
        // a text search, so an entry that cannot work now does nothing.
        guard
            case .keep(let current) = discovery.rebind(
                stored, content: discoveryContent, snapshot: libraryModel.smartSearch?.snapshot)
        else { return }
        select(current)
    }

    private func record(_ query: String) {
        var next = history
        next.record(query)
        guard next != history else { return }
        history = next
        // Keep structured entries only while their title is still in the bounded history.
        historySuggestions = historySuggestions.filter { next.queries.contains($0.key) }
    }

    private func clearHistory() {
        history.clear()
        historySuggestions = [:]
        recentRepresentatives = [:]
    }

    private var recentRepresentativesRevision: String {
        "\(libraryModel.timelineRevision)|\(history.queries.joined(separator: "\u{1F}"))"
    }
}

/// Hardware-keyboard and iPadOS menu-bar commands. They act on the focused window through the target that
/// `MobileMainTabView` publishes, so two windows never share navigation state.
private struct MobileNavigationCommands: Commands {
    @FocusedValue(\.mobileSceneCommands) private var target
    @AppStorage(AppSettingsKey.mapAndPlacesEnabled) private var mapAndPlacesEnabled =
        AppSettingsDefault.mapAndPlacesEnabled

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(String(localized: "tab.settings")) {
                target?.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(target == nil || !MobileAppProtection.gate.admits(.app))
        }
        CommandMenu(String(localized: "menu.go")) {
            ForEach(Array(MobileTab.allCases.filter { $0 != .map || mapAndPlacesEnabled }.enumerated()), id: \.element)
            { index, tab in
                Button(tab.title) {
                    target?.selectTab(tab)
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                .disabled(target == nil || !MobileAppProtection.gate.admits(.app))
            }
            Divider()
            Button(MobileTab.search.title) {
                target?.find()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(target == nil || !MobileAppProtection.gate.admits(.app))
        }
    }
}

private struct MobileUnsupportedDeviceView: View {
    var body: some View {
        Metal3UnsupportedDeviceView(productName: ProductBrand.displayName)
    }
}

/// Metal 3 capability gate (a genuine hardware capability check, not a platform fork - the simulator reports
/// capable via `UIKitTimelineMetalCapability`).
enum MobileMetal3Runtime {
    static func isSupported() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        return UIKitTimelineMetalCapability.supportsTimelineGrid(device: device)
    }
}
