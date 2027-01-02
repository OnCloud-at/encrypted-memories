import AppRouteIntents
import DesignSystemCore
import MLSearchCore
import PhotoLibraryBackupAdapter
import PhotosCore
import SwiftUI

#if os(macOS)
    import AppKit
#endif

@MainActor
enum IntroductionLaunch {
    private static let launchHistory: Introductions? = {
        #if ENCRYPTED_MEMORIES_UPGRADE_TEST
            return nil
        #else
            #if DEBUG
                #if os(iOS)
                    if MobileUITestLaunch.isRequested {
                        let arguments = ProcessInfo.processInfo.arguments
                        let firstSignIn = arguments.contains("-EncryptedMemoriesIntroductionFirstSignIn")
                        guard firstSignIn || arguments.contains("-EncryptedMemoriesIntroductionUpdate"),
                            let defaults = UserDefaults(suiteName: "introduction-fixture")
                        else { return nil }
                        if arguments.contains("-EncryptedMemoriesIntroductionReset") {
                            defaults.removePersistentDomain(forName: "introduction-fixture")
                        }
                        let history = Introductions(
                            release: ReleaseIntroduction.number, defaults: defaults, existingLibrary: { !firstSignIn })
                        // An installation that has seen the new page and signed in two days ago.
                        if arguments.contains("-EncryptedMemoriesIntroductionReturning") {
                            history.signedIn(at: .now.addingTimeInterval(-172_800))
                            history.releaseAppeared()
                        }
                        return history
                    }
                #endif
                if NSClassFromString("XCTestCase") != nil
                    || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                {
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

    /// A card stays away under the lock and after a link or widget, like the other introductions.
    static func card(offersBackup: () -> Bool?, hasPeople: () -> Bool) -> Introductions.Card? {
        guard admitted, !AppRoutes.inbox.hasExternalArrival else { return nil }
        return history?.card(now: .now, offersBackup: offersBackup, hasPeople: hasPeople)
    }

    static var releaseTakesPriority: Bool { history?.releaseTakesPriority == true }

    static var welcomes: Bool {
        admitted
            && history?.offer(
                session: .signedOut, external: AppRoutes.inbox.hasExternalArrival) == .welcome
    }
}

struct PhotoBackupAccessNote: View {
    let access: PhotoBackupAccessState
    var backupEnabled = true
    var offersSettings = false

    var body: some View {
        if access == .limited {
            Text(L10n.string(backupEnabled ? "settings.photos_backup_limited" : "intro.backup_limited"))
                .foregroundStyle(.secondary)
        } else if access.isDenied {
            #if os(macOS)
                Text("settings.photos_backup_denied_macos").foregroundStyle(.orange)
            #else
                Text("settings.photos_backup_denied_ios").foregroundStyle(.orange)
            #endif
        }
        if offersSettings, access == .limited || access.isDenied, let settingsURL = URL(string: Self.settingsLocation) {
            Link(L10n.string("action.open_settings"), destination: settingsURL)
        }
    }

    private static var settingsLocation: String {
        #if os(macOS)
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos"
        #else
            UIApplication.openSettingsURLString
        #endif
    }
}

/// One short card inside the content. Closing it and using its button both finish it.
struct IntroductionCard: View {
    let card: Introductions.Card
    let action: () -> Void

    var body: some View {
        // Scrolls only when the largest text sizes leave no room for the whole card.
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .frame(maxWidth: 420)
        .background(.ultraThickMaterial, in: .rect(cornerRadius: 26))
        .clipShape(.rect(cornerRadius: 26))
    }

    private var content: some View {
        let backup = card == .backup
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    L10n.string(backup ? "intro.backup_hint_title" : "people.tip_title"),
                    systemImage: backup ? "arrow.up.circle" : "person.2"
                )
                .font(.headline)
                Spacer()
                Button(L10n.string("action.dismiss"), systemImage: "xmark") { IntroductionLaunch.history?.finish(card) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            Text(L10n.string(backup ? "intro.backup_hint" : "people.tip_message"))
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                IntroductionLaunch.history?.finish(card)
                action()
            } label: {
                Text(L10n.string(backup ? "empty.set_up_backup" : "people.view"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("introduction.card.\(card.rawValue)")
        }
        .padding()
    }
}

/// The release belongs to the window that claimed it.
struct ReleaseIntroductionSheet: ViewModifier {
    let ready: Bool
    let smartSearch: () -> MLSmartSearchController?
    let backup: PhotoLibraryBackupController?
    @Environment(\.scenePhase) private var phase
    @State private var window = UUID()
    @State private var isPresented = false
    @State private var presentingHistory: Introductions?
    @State private var isFirstTour = false
    @State private var pictures: [ReleasePage.Picture] = []
    #if os(macOS)
        @State private var quittingWindow: NSWindow?
    #endif

    private var canShow: Bool {
        guard ready, phase == .active, IntroductionLaunch.admitted,
            IntroductionLaunch.history?.offer(
                session: AppRoutes.inbox.session, external: AppRoutes.inbox.hasExternalArrival,
                libraryReady: true) == .release
        else { return false }
        // The controller starts with a placeholder until it reads the saved switch.
        guard let snapshot = smartSearch()?.snapshot else { return true }
        return snapshot.hasRestoredState || snapshot.removal == .unknown
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented, onDismiss: releaseClaim) {
                ReleasePage(
                    pictures: pictures, isFirstTour: isFirstTour, search: smartSearch(),
                    backup: backup,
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
                isFirstTour = history.isFirstTour
                pictures = ReleaseIntroduction.pictures(search: smartSearch(), isFirstTour: isFirstTour)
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

    private func releaseClaim() {
        presentingHistory?.closeRelease(for: window)
        presentingHistory = nil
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
