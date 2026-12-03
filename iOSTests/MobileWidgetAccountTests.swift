#if DEBUG
    import AppleSecurityCore
    import Combine
    import Foundation
    import MemoriesFeature
    import OnThisDayWidgetCore
    import OnThisDayWidgetWriter
    import PhotosCore
    import ProtonAuth
    import Testing

    @testable import EncryptedMemoriesMobile

    /// The widget follows one account value per settled session state, through the publisher the account runtime
    /// subscribes to. A combination of the single session properties saw an unreadable session as a sign-out first,
    /// and a sign-out turns the Widgets switch off.
    @Suite(.serialized) @MainActor struct MobileWidgetAccountTests {
        private let session = ProtonSession(
            uid: "account-a", accessToken: "access", refreshToken: "refresh", keyPassword: "key")

        private final class AccountRecording {
            var accounts: [OnThisDayWidgetExporter.Account] = []
            var subscription: AnyCancellable?
        }

        /// A session model around its own store, its publisher recorded from the given state on.
        private func model(
            from state: ProtonAuthState, store: SessionKeychainStore? = nil,
            startupCleanup: ProtonAuthStartupCleanup? = nil
        ) -> (MobileSessionModel, AccountRecording) {
            let model = MobileSessionModel(
                isolatedStore: store
                    ?? SessionKeychainStore(
                        service: "widget-account-tests-\(UUID().uuidString)", account: "default",
                        accessibility: .afterFirstUnlockThisDeviceOnly),
                startupCleanup: startupCleanup)
            model.applyForTesting(state)
            let recorder = AccountRecording()
            recorder.subscription = model.widgetAccounts.dropFirst().sink { recorder.accounts.append($0) }
            return (model, recorder)
        }

        @Test func aSavedSessionThatCannotBeReadReachesTheWidgetOnlyAsUnreadable() {
            let (model, recorder) = model(from: .checking)
            model.applyForTesting(.signedOut(error: "unreadable"), readsSavedSession: true)
            #expect(recorder.accounts == [.sessionUnreadable])
        }

        /// A start whose cleanup has not succeeded reports a sign-in failure from its read of the saved session; the
        /// widget sees a session that stays but cannot be read.
        @Test func aStartWhoseCleanupDidNotSucceedReachesTheWidgetAsUnreadable() {
            let (model, recorder) = model(from: .checking)
            model.bootstrapForTesting()
            #expect(model.authState.readsSavedSession)
            #expect(recorder.accounts == [.sessionUnreadable])
        }

        /// After its cleanup, a start reads a saved session that the Keychain holds but that cannot be decoded: the
        /// item stays, and the widget sees a session that stays but cannot be read.
        @Test func aStartThatCannotDecodeTheSavedSessionReachesTheWidgetAsUnreadable() throws {
            let keychain = MemoryKeychainStore()
            let service = "widget-account-tests-\(UUID().uuidString)"
            let item = AppleKeychainItem(
                service: service, account: "default", accessibility: .afterFirstUnlockThisDeviceOnly)
            try keychain.setData(Data("not a session".utf8), for: item)
            let store = SessionKeychainStore(
                service: service, account: "default", keychain: keychain,
                accessibility: .afterFirstUnlockThisDeviceOnly)
            let (model, recorder) = model(from: .checking, store: store, startupCleanup: .succeededForTesting())
            model.bootstrapForTesting()
            guard case .signedOut(let error) = model.authState.state else {
                Issue.record("a saved session that cannot be decoded reports a sign-out")
                return
            }
            #expect(error != nil)
            #expect(model.authState.readsSavedSession)
            #expect(recorder.accounts == [.sessionUnreadable])
            #expect(try keychain.data(for: item) == Data("not a session".utf8), "the item stays where it is")
        }

        @Test func aStartThatReadsTheSessionSignsIn() {
            let (model, recorder) = model(from: .checking)
            model.applyForTesting(.signedIn(session), readsSavedSession: true)
            #expect(recorder.accounts == [.signedIn(id: "account-a")])
        }

        @Test func aStartWithoutASavedSessionIsASignOut() {
            let (model, recorder) = model(from: .checking)
            model.applyForTesting(.signedOut(error: nil), readsSavedSession: true)
            #expect(recorder.accounts == [.signedOut])
        }

        @Test func aSignOutIsASignOut() {
            let (model, recorder) = model(from: .signedIn(session))
            model.applyForTesting(.signedOut(error: nil))
            #expect(recorder.accounts == [.signedOut])
        }

        /// The sign-out still ends the session when the Keychain item cannot be deleted; the error is no unreadable
        /// saved session, so the switch goes off as at every sign-out.
        @Test func aSignOutWhoseKeychainDeleteFailsIsASignOut() {
            let (model, recorder) = model(from: .signedIn(session))
            model.applyForTesting(.signedOut(error: "keychain"))
            #expect(recorder.accounts == [.signedOut])
        }

        @Test func aFailedSignInIsASignOut() {
            let (model, recorder) = model(from: .signedOut(error: nil))
            model.applyForTesting(.authenticating(.requestingLink))
            model.applyForTesting(.signedOut(error: "failed"))
            #expect(recorder.accounts == [.unknown, .signedOut])
        }

        @Test func aSignInSignsIn() {
            let (model, recorder) = model(from: .signedOut(error: nil))
            model.applyForTesting(.authenticating(.requestingLink))
            model.applyForTesting(.signedIn(session))
            #expect(recorder.accounts == [.unknown, .signedIn(id: "account-a")])
        }

        /// The account runtime follows the widget account only through `widgetAccounts`: an unreadable session at a
        /// start keeps the switch, and a sign-out afterwards turns it off.
        @Test func theRuntimeKeepsTheSwitchThroughAnUnreadableSession() throws {
            let suite = "widget-account-tests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: AppSettingsKey.widgetsEnabled)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer { try? FileManager.default.removeItem(at: root) }
            let exporter = OnThisDayWidgetExporter(
                store: OnThisDayWidgetStore(folder: OnThisDayWidgetFolder(url: root, keychain: MemoryKeychainStore())),
                defaults: defaults, thumbnail: { _ in nil }, reloadTimelines: {}, observesSystemChanges: false)
            let (session, _) = model(from: .checking)
            let runtime = MobileAccountRuntime(
                sessionModel: session, libraryModel: MobileLibraryModel(), connectedScenes: { [] },
                smartSearchForegroundChanged: { _ in }, widgetExporter: exporter)
            runtime.start()

            session.applyForTesting(.signedOut(error: "unreadable"), readsSavedSession: true)
            #expect(WidgetConsentPolicy.isEnabled(defaults: defaults), "an unreadable session keeps the switch")
            session.applyForTesting(.signedOut(error: nil))
            #expect(!WidgetConsentPolicy.isEnabled(defaults: defaults), "a sign-out turns it off")
        }
    }
#endif
