import AppRouteIntents
import DesignSystemCore
import MLSearchCore
import PhotoLibraryBackupAdapter
import PhotosCore
import SwiftUI
import TipKit
import UploadCore

@MainActor
enum IntroductionLaunch {
    private static let launchHistory: Introductions? = {
        #if ENCRYPTED_MEMORIES_UPGRADE_TEST
            Tips.hideAllTipsForTesting()
            return nil
        #else
            #if DEBUG
                #if os(iOS)
                    if MobileUITestLaunch.isRequested {
                        Tips.hideAllTipsForTesting()
                        let arguments = ProcessInfo.processInfo.arguments
                        guard arguments.contains("-EncryptedMemoriesIntroductionUpdate"),
                            let defaults = UserDefaults(suiteName: "introduction-fixture")
                        else { return nil }
                        if arguments.contains("-EncryptedMemoriesIntroductionReset") {
                            defaults.removePersistentDomain(forName: "introduction-fixture")
                        }
                        return Introductions(
                            release: ReleaseIntroduction.number, defaults: defaults, existingLibrary: { true })
                    }
                #endif
                if NSClassFromString("XCTestCase") != nil
                    || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                {
                    Tips.hideAllTipsForTesting()
                    return nil
                }
            #endif
            return Introductions(release: ReleaseIntroduction.number)
        #endif
    }()

    static var history: Introductions? {
        #if os(iOS)
            guard UIApplication.shared.isProtectedDataAvailable else { return nil }
        #endif
        return launchHistory
    }

    /// The saved session can open in the background without any window.
    static func signedIn() { launchHistory?.signedIn(at: .now) }

    static var admitted: Bool {
        #if os(iOS)
            MobileAppProtection.gate.admits(.app)
        #else
            MacAppProtection.shared.gate.admits(.app)
        #endif
    }

    static var releaseTakesPriority: Bool { history?.releaseTakesPriority == true }

    static var welcomes: Bool {
        admitted
            && history?.offer(
                session: .signedOut, external: AppRoutes.inbox.hasExternalArrival, now: .now) == .welcome
    }

    static let tips: TipGroup? = {
        guard (try? Tips.configure([.displayFrequency(.daily)])) != nil else { return nil }
        return TipGroup(.firstAvailable) {
            BackupTip()
            PeopleTip()
        }
    }()
}

private struct BackupTip: Tip {
    @Parameter static var eligible: Bool = false
    var rules: [Rule] { #Rule(Self.$eligible) { $0 == true } }
    var title: Text { Text(L10n.string("intro.backup")) }
    var message: Text? { Text(L10n.string("intro.backup_tip")) }
    var image: Image? { Image(systemName: "arrow.up.circle") }
    var actions: [Action] { Action(title: L10n.string("empty.set_up_backup")) }
    var options: [any TipOption] { MaxDisplayCount(1) }
}

private struct PeopleTip: Tip {
    @Parameter static var eligible: Bool = false
    var rules: [Rule] { #Rule(Self.$eligible) { $0 == true } }
    var title: Text { Text(L10n.string("people.tip_title")) }
    var message: Text? { Text(L10n.string("people.tip_message")) }
    var image: Image? { Image(systemName: "person.2") }
    var actions: [Action] { Action(title: L10n.string("people.view")) }
    var options: [any TipOption] { MaxDisplayCount(1) }
}

/// The release belongs to the window, so a link can open any tab after the sheet closes.
struct ReleaseIntroductionSheet: ViewModifier {
    let ready: Bool
    let smartSearch: () -> MLSmartSearchController?
    let openSearch: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var window = UUID()
    @State private var isPresented = false
    @State private var presentingHistory: Introductions?
    @State private var pictures: [ReleasePage.Picture] = []
    @State private var requestedSearch = false

    private var canShow: Bool {
        ready && phase == .active && IntroductionLaunch.admitted
            && IntroductionLaunch.history?.offer(
                session: AppRoutes.inbox.session, external: AppRoutes.inbox.hasExternalArrival,
                libraryReady: true, now: .now) == .release
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented, onDismiss: dismissed) {
                ReleasePage(
                    pictures: pictures,
                    openTarget: ReleaseIntroduction.canOpenSearch(smartSearch()) ? { requestedSearch = true } : nil
                )
                .onAppear {
                    if IntroductionLaunch.admitted { presentingHistory?.releaseAppeared() } else { isPresented = false }
                }
            }
            .task(id: canShow) {
                guard !Task.isCancelled, canShow, let history = IntroductionLaunch.history,
                    history.claimRelease(for: window)
                else {
                    return
                }
                presentingHistory = history
                pictures = ReleaseIntroduction.pictures(search: smartSearch())
                isPresented = true
            }
            .onChange(of: IntroductionLaunch.admitted) { _, admitted in
                if !admitted {
                    isPresented = false
                    releaseClaim()
                }
            }
            .onDisappear { releaseClaim() }
    }

    private func releaseClaim() {
        presentingHistory?.closeRelease(for: window)
        presentingHistory = nil
    }

    private func dismissed() {
        defer { requestedSearch = false }
        guard presentingHistory != nil else { return }
        releaseClaim()
        if requestedSearch, IntroductionLaunch.admitted, ReleaseIntroduction.canOpenSearch(smartSearch()) {
            openSearch()
        }
    }
}

struct LibraryIntroductions: ViewModifier {
    let ready: Bool
    let uploads: UploadQueueStats?
    let backup: () -> LibraryEmptyBackupAction?
    let automaticBackupIsRunning: Bool
    let backupIsOff: Bool
    var search: MLSmartSearchController?
    var openPeople: () -> Void = {}
    @Environment(\.scenePhase) private var phase
    @State private var place = PhotoLibraryContinuedBackupPrompt.Asker(marker: .stored())
    @State private var showsTip = false
    @State private var currentTip: (any Tip)?
    @State private var peopleSource: ObjectIdentifier?
    #if os(iOS)
        @Environment(\.introductionProbe) private var probe
    #endif

    private var interrupted: Bool {
        if !IntroductionLaunch.admitted || automaticBackupIsRunning || (uploads?.active ?? 0) > 0
            || (uploads?.queued ?? 0) > 0
        {
            return true
        }
        #if os(iOS)
            return probe == nil || PhotoBackupContinuedTask.shared.submission.hasActiveTask
        #else
            return false
        #endif
    }

    private var commonAdmission: Bool { ready && phase == .active && IntroductionLaunch.admitted }

    private var canShowBackup: Bool {
        guard commonAdmission, !interrupted, let history = IntroductionLaunch.history else { return false }
        return history.offer(
            session: AppRoutes.inbox.session, external: AppRoutes.inbox.hasExternalArrival,
            libraryReady: true, backupAvailableAndOff: backupIsOff, now: .now) == .backup
            && backup()?.isOffered(for: .all) == true
    }

    private var peopleSearch: MLSmartSearchController? {
        guard commonAdmission, !interrupted, IntroductionLaunch.tips != nil,
            !(currentTip is BackupTip && canShowBackup), let history = IntroductionLaunch.history,
            history.offersPeople(
                session: AppRoutes.inbox.session, external: AppRoutes.inbox.hasExternalArrival,
                libraryReady: true, now: .now),
            let search, search.snapshot.isEnabled, search.snapshot.removal == .none
        else { return nil }
        return search
    }

    private var canShowPeople: Bool {
        peopleSearch.map(ObjectIdentifier.init) == peopleSource && peopleSource != nil
    }

    private var canShowTip: Bool {
        if currentTip is BackupTip { return canShowBackup }
        if currentTip is PeopleTip { return canShowPeople }
        return false
    }

    func body(content: Content) -> some View {
        let canShow = canShowTip
        content
            .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
                if showsTip, canShow, let tip = currentTip {
                    TipView(tip) { _ in
                        tip.invalidate(reason: .actionPerformed)
                        if tip is PeopleTip, canShowPeople { openPeople() }
                        if tip is BackupTip, let action = backup(), action.isOffered(for: .all) { action.perform() }
                    }
                    .frame(maxWidth: 350)
                    .padding(.horizontal)
                }
            }
            .task {
                guard let group = IntroductionLaunch.tips else { return }
                for await tip in group.currentTipUpdates { currentTip = tip }
            }
            .onChange(of: canShowBackup, initial: true) { _, eligible in
                if phase == .active { BackupTip.eligible = eligible }
            }
            .onChange(of: canShowPeople, initial: true) { _, eligible in
                if phase == .active { PeopleTip.eligible = eligible }
            }
            .task(id: peopleSearch.map(ObjectIdentifier.init)) { await findVisiblePeople() }
            .task(id: canShow ? currentTip?.id : nil) { await presentTip() }
            .onDisappear { place.questionClosed() }
    }

    private func findVisiblePeople() async {
        peopleSource = nil
        guard let search = peopleSearch, let changes = await search.lifecycleActor.peopleChanges() else { return }
        let source = ObjectIdentifier(search)
        for await _ in changes {
            guard !Task.isCancelled, peopleSearch === search else { return }
            if case .invalidated = PeopleTip().status { return }
            if await (try? search.lifecycleActor.hasVisiblePeople()) == true, !Task.isCancelled,
                peopleSearch === search
            {
                peopleSource = source
            } else {
                peopleSource = nil
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func presentTip() async {
        if showsTip {
            showsTip = false
            place.questionClosed()
        }
        guard canShowTip else { return }
        let start = ContinuousClock.now
        place.sceneBecameActive(at: start)
        while !Task.isCancelled, ContinuousClock.now < start + .seconds(6) {
            #if os(iOS)
                place.coverChanged(isCovered: probe?.coversPlace(ownQuestionShows: false) != false, at: .now)
            #endif
            switch place.nextWhenCalm(at: .now) {
            case .none: return
            case .ask:
                showsTip = canShowTip
                if !showsTip { place.questionClosed() }
                return
            case .held, .wait:
                #if os(iOS)
                    try? await Task.sleep(for: MobileContinuedBackupPromptModifier.coverCheckInterval)
                #else
                    try? await Task.sleep(for: PhotoLibraryContinuedBackupPrompt.Asker.calmDelay)
                #endif
            }
        }
    }
}
