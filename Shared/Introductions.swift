import AppRouteIntents
import DesignSystemCore
import MLSearchCore
import PhotoLibraryBackupAdapter
import PhotosCore
import SwiftUI
import TipKit
import UploadCore
#if os(macOS)
    import AppKit
#endif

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
    #if os(macOS)
        @State private var quittingWindow: NSWindow?
    #endif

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
                    openTarget: ReleaseIntroduction.canOpenSearch(smartSearch()) ? requestSearch : nil,
                    close: { isPresented = false }
                )
                .onAppear {
                    if IntroductionLaunch.admitted { presentingHistory?.releaseAppeared() } else { isPresented = false }
                }
                #if os(macOS)
                    .background {
                        IntroductionQuitShortcut { parent in
                            quittingWindow = parent
                            isPresented = false
                        }
                    }
                #endif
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
            #if os(macOS)
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { note in
                    guard let quittingWindow, note.object as? NSWindow === quittingWindow,
                        quittingWindow.attachedSheet == nil
                    else { return }
                    self.quittingWindow = nil
                    NSApp.terminate(nil)
                }
            #endif
    }

    private func requestSearch() {
        requestedSearch = true
        isPresented = false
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

#if os(macOS)
    /// AppKit disables Quit while the sheet is attached. Close this sheet before asking the app to quit.
    private struct IntroductionQuitShortcut: NSViewRepresentable {
        let closeForQuit: (NSWindow) -> Void

        func makeNSView(context: Context) -> MonitorView { MonitorView() }

        func updateNSView(_ view: MonitorView, context: Context) { view.closeForQuit = closeForQuit }

        static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.removeMonitor() }

        final class MonitorView: NSView {
            var closeForQuit: ((NSWindow) -> Void)?
            private var monitor: Any?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                removeMonitor()
                guard window != nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, let sheet = window, event.window === sheet, let parent = sheet.sheetParent,
                        event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                        event.charactersIgnoringModifiers?.lowercased() == "q", let closeForQuit
                    else { return event }
                    closeForQuit(parent)
                    return nil
                }
            }

            func removeMonitor() {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
        }
    }
#endif

struct LibraryIntroductions: ViewModifier {
    let ready: Bool
    let uploads: UploadQueueStats?
    let backup: () -> LibraryEmptyBackupAction?
    let automaticBackupIsRunning: Bool
    let backupIsOff: Bool
    @Environment(\.scenePhase) private var phase
    @State private var place = PhotoLibraryContinuedBackupPrompt.Asker(marker: .stored())
    @State private var showsTip = false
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

    private var canShowTip: Bool {
        guard ready, phase == .active, !interrupted, let history = IntroductionLaunch.history else { return false }
        return history.offer(
            session: AppRoutes.inbox.session, external: AppRoutes.inbox.hasExternalArrival,
            libraryReady: true, backupAvailableAndOff: backupIsOff, now: .now) == .backup
            && IntroductionLaunch.tips?.currentTip != nil
    }

    func body(content: Content) -> some View {
        let canShow = canShowTip
        content
            .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
                if showsTip, canShow, let tip = IntroductionLaunch.tips?.currentTip {
                    TipView(tip) { _ in
                        tip.invalidate(reason: .actionPerformed)
                        if let action = backup(), action.isOffered(for: .all) { action.perform() }
                    }
                    .frame(maxWidth: 350)
                    .padding(.horizontal)
                }
            }
            .task(id: canShow) { await presentTip() }
            .onDisappear { place.questionClosed() }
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
                showsTip = canShowTip && backup()?.isOffered(for: .all) == true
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
