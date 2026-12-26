import AppRouteIntents
import DesignSystemCore
import PhotoLibraryBackupAdapter
import PhotosCore
import SwiftUI
import TipKit
import UploadCore

@MainActor
enum IntroductionLaunch {
    static let history: Introductions? = {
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
                        return Introductions(release: ReleasePage.number, defaults: defaults, existingLibrary: { true })
                    }
                #endif
                if NSClassFromString("XCTestCase") != nil
                    || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                {
                    Tips.hideAllTipsForTesting()
                    return nil
                }
            #endif
            #if os(iOS)
                guard UIApplication.shared.isProtectedDataAvailable else { return nil }
            #endif
            return Introductions(release: ReleasePage.number)
        #endif
    }()

    static func update(session: AppRouteSessionState) {
        if session == .usable { history?.signedIn(at: .now) }
        AppRoutes.inbox.update(session: session)
    }

    static var canPresent: Bool { admitted && AppRoutes.inbox.arrivals == 0 }

    static var admitted: Bool {
        #if os(iOS)
            MobileAppProtection.gate.admits(.app)
        #else
            MacAppProtection.shared.gate.admits(.app)
        #endif
    }

    static var welcomes: Bool {
        admitted && history?.offer(session: .signedOut, external: AppRoutes.inbox.arrivals > 0, now: .now) == .welcome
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
    let smartSearch: () -> Bool?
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

    private var offer: Introductions.Offer? {
        guard ready, phase == .active, IntroductionLaunch.admitted, let history = IntroductionLaunch.history else {
            return nil
        }
        #if os(iOS)
            guard probe != nil else { return nil }
        #endif
        let next = history.offer(
            session: AppRoutes.inbox.session, external: AppRoutes.inbox.arrivals > 0,
            libraryReady: (uploads?.active ?? 0) == 0 && (uploads?.queued ?? 0) == 0,
            backupAvailableAndOff: backup()?.isOffered(for: .all) == true, now: .now)
        if next == .backup, IntroductionLaunch.tips?.currentTip == nil { return nil }
        return next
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
                    if requestedSearch, IntroductionLaunch.canPresent {
                        requestedSearch = false
                        openSearch()
                    }
                }
            ) {
                ReleasePage(pictures: pictures) { requestedSearch = true }
                    .onAppear { IntroductionLaunch.history?.releaseAppeared(at: .now) }
            }
            .task(id: candidate) { await present(candidate) }
            .onChange(of: IntroductionLaunch.canPresent) { _, allowed in if !allowed { presentsRelease = false } }
            .onDisappear { place.questionClosed() }
    }

    private func present(_ candidate: Introductions.Offer?) async {
        if showsTip {
            showsTip = false
            place.questionClosed()
        }
        guard let candidate, !presentsRelease else { return }
        place.sceneBecameActive(at: .now)
        while !Task.isCancelled {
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
                    pictures = ReleasePage.pictures(smartSearch: smartSearch())
                    if pictures.isEmpty {
                        IntroductionLaunch.history?.releaseAppeared(at: .now)
                        place.questionClosed()
                    } else {
                        presentsRelease = true
                    }
                } else {
                    showsTip = true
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
