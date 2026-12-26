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

    static var canPresent: Bool {
        #if os(iOS)
            let admitted = MobileAppProtection.gate.admits(.app)
        #else
            let admitted = MacAppProtection.shared.gate.admits(.app)
        #endif
        return admitted && !AppRoutes.inbox.hasExternalArrival
    }

    static var welcomes: Bool {
        canPresent && history?.offer(session: .signedOut, external: false, now: .now) == .welcome
    }

    static let tips: TipGroup? = {
        guard (try? Tips.configure([.displayFrequency(.daily)])) != nil else { return nil }
        return TipGroup(.firstAvailable) { BackupTip() }
    }()
}

private struct BackupTip: Tip {
    var title: Text { Text(L10n.string("intro.backup")) }
    var message: Text? { Text(L10n.string("intro.backup_tip")) }
    var image: Image? { Image(systemName: "arrow.up.circle") }
    var actions: [Action] { Action(title: L10n.string("empty.set_up_backup")) }
    var options: [any TipOption] { MaxDisplayCount(1) }
}

struct LibraryIntroductions: ViewModifier {
    let ready: Bool
    let uploads: UploadQueueStats?
    let backup: () -> LibraryEmptyBackupAction?
    let automaticBackupIsRunning: Bool
    let backupIsOff: Bool
    let smartSearch: () -> MLSmartSearchController?
    let openSearch: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var place = PhotoLibraryContinuedBackupPrompt.Asker(marker: .stored())
    @State private var presentsRelease = false
    @State private var pictures: [ReleasePage.Picture] = []
    @State private var showsTip = false
    @State private var requestedSearch = false
    #if os(iOS)
        @Environment(\.introductionProbe) private var probe
    #endif

    private var interrupted: Bool {
        if !IntroductionLaunch.canPresent || automaticBackupIsRunning || (uploads?.active ?? 0) > 0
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

    private var offer: Introductions.Offer? {
        guard ready, phase == .active, !interrupted, let history = IntroductionLaunch.history else { return nil }
        let next = history.offer(
            session: AppRoutes.inbox.session, external: false,
            libraryReady: true, backupAvailableAndOff: backupIsOff, now: .now)
        return next == .backup && IntroductionLaunch.tips?.currentTip == nil ? nil : next
    }

    func body(content: Content) -> some View {
        let candidate = offer
        content
            .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
                if showsTip, candidate == .backup, let tip = IntroductionLaunch.tips?.currentTip {
                    TipView(tip) { _ in
                        tip.invalidate(reason: .actionPerformed)
                        if let action = backup(), action.isOffered(for: .all) { action.perform() }
                    }
                    .frame(maxWidth: 350)
                    .padding(.horizontal)
                }
            }
            .sheet(
                isPresented: $presentsRelease,
                onDismiss: {
                    place.questionClosed()
                    defer { requestedSearch = false }
                    if requestedSearch, !interrupted, ReleaseIntroduction.canOpenSearch(smartSearch()) { openSearch() }
                }
            ) {
                ReleasePage(
                    pictures: pictures,
                    openTarget: ReleaseIntroduction.canOpenSearch(smartSearch()) ? { requestedSearch = true } : nil
                )
                .onAppear { IntroductionLaunch.history?.releaseAppeared() }
            }
            .task(id: presentsRelease ? nil : candidate) { if !presentsRelease { await present(candidate) } }
            .onChange(of: interrupted) { _, blocked in if blocked { presentsRelease = false } }
            .onDisappear { place.questionClosed() }
    }

    private func present(_ candidate: Introductions.Offer?) async {
        if showsTip {
            showsTip = false
            place.questionClosed()
        }
        guard let candidate, !presentsRelease else { return }
        let start = ContinuousClock.now
        place.sceneBecameActive(at: start)
        while !Task.isCancelled, ContinuousClock.now < start + .seconds(6) {
            #if os(iOS)
                place.coverChanged(isCovered: probe?.coversPlace(ownQuestionShows: false) != false, at: .now)
            #endif
            switch place.nextWhenCalm(at: .now) {
            case .none: return
            case .ask:
                guard candidate == offer else {
                    place.questionClosed()
                    return
                }
                if candidate == .release {
                    pictures = ReleaseIntroduction.pictures(search: smartSearch())
                    presentsRelease = true
                } else if backup()?.isOffered(for: .all) == true {
                    showsTip = true
                } else {
                    place.questionClosed()
                }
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
