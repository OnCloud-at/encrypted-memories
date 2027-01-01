import Foundation
import PhotosCore
import SwiftUI
import TimelineCore

#if DEBUG
    import TimelineUIKitFeature

    /// Starts the app signed in to the offline fixture account when a UI test passes `fixtureArgument`.
    /// Debug builds only: the App Store build contains neither this switch nor the fixture.
    @MainActor
    enum MobileUITestLaunch {
        nonisolated static let fixtureArgument = "-EncryptedMemoriesUITestFixture"
        private static var fixture: MobileSignedInFixture?

        /// With this argument the session model skips the saved account, so no real account service starts.
        nonisolated static var isRequested: Bool {
            ProcessInfo.processInfo.arguments.contains(fixtureArgument)
        }

        /// A fixed day for On This Day, `-EncryptedMemoriesFixtureToday 2026-11-28`: the fixture memories and the area
        /// use the same day, also when a test runs across midnight. Noon of that day in the current calendar.
        nonisolated static var fixtureToday: Date? {
            guard isRequested else { return nil }
            return fixtureToday(arguments: ProcessInfo.processInfo.arguments)
        }

        /// The day that `arguments` set, or nil without the argument. A malformed day stops the fixture with a clear
        /// message instead of running on the real date.
        nonisolated static func fixtureToday(arguments: [String], calendar: Calendar = .current) -> Date? {
            guard let index = arguments.firstIndex(of: "-EncryptedMemoriesFixtureToday") else { return nil }
            guard arguments.indices.contains(index + 1), let day = fixtureDay(arguments[index + 1], calendar: calendar)
            else {
                preconditionFailure("-EncryptedMemoriesFixtureToday needs a valid day as YYYY-MM-DD")
            }
            return day
        }

        /// Noon of `text` (YYYY-MM-DD) in `calendar`, or nil when the text is not a valid day.
        nonisolated static func fixtureDay(_ text: String, calendar: Calendar = .current) -> Date? {
            let parts = text.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 3, parts.map(\.count) == [4, 2, 2] else { return nil }
            let numbers = parts.compactMap { Int($0) }
            guard numbers.count == 3 else { return nil }
            var components = DateComponents(year: numbers[0], month: numbers[1], day: numbers[2], hour: 12)
            components.calendar = calendar
            guard components.isValidDate(in: calendar) else { return nil }
            return calendar.date(from: components)
        }

        /// On This Day of the fixture account, on the fixed day when a test sets one.
        static func makeOnThisDayModel(_ account: OnThisDayAccount) -> OnThisDayModel {
            OnThisDayModel(
                accountID: account.id, seenStore: account.makeSeenStore(), hiddenStore: account.makeHiddenStore(),
                now: { fixtureToday ?? Date() })
        }

        /// Only the existing offline launch path admits the longer library.
        nonisolated static var usesLargeGridFixture: Bool {
            isRequested && ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesLargeGridFixture")
        }

        static var usesLargeDuplicatesFixture: Bool {
            ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDuplicatesLargeFixture")
        }

        /// The fixture account has no Smart Search index. This argument supplies matches from its still photos.
        nonisolated static var usesSimilarPhotosFixture: Bool {
            isRequested && ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesSimilarPhotosFixture")
        }

        nonisolated static func appLockFixtureResult(
            arguments: [String] = ProcessInfo.processInfo.arguments
        ) -> DeviceOwnerAuthResult? {
            guard arguments.contains(fixtureArgument),
                let index = arguments.firstIndex(of: "-EncryptedMemoriesAppLockFixture"),
                arguments.indices.contains(index + 1)
            else { return nil }
            switch arguments[index + 1] {
            case "success": return .success
            case "cancelled": return .cancelled
            case "failed": return .failed
            case "noDeviceLock": return .noDeviceLock
            default: return nil
            }
        }

        /// Exercise retention at the last production density without navigating repeated zoom menus.
        nonisolated static var denseGridSmokeLevel: Int? {
            usesLargeGridFixture && ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDenseGridSmoke")
                ? Int.max : nil
        }

        /// With `-EncryptedMemoriesRevertFixtureFails` the fixture backend refuses every revert to original, so a UI
        /// test can show the failure alert.
        nonisolated static var revertFixtureFails: Bool {
            isRequested && ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesRevertFixtureFails")
        }

        /// With `-EncryptedMemoriesRevertFixtureFailsAfterFile <path>` the fixture backend holds every revert until a
        /// file exists at the path and then refuses it. A UI test closes the viewer first and creates the file
        /// afterwards, so the failure arrives after the viewer closed.
        nonisolated static var revertFixtureGateFile: URL? {
            guard isRequested else { return nil }
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-EncryptedMemoriesRevertFixtureFailsAfterFile"),
                arguments.indices.contains(index + 1)
            else { return nil }
            return URL(fileURLWithPath: arguments[index + 1])
        }

        /// With `-EncryptedMemoriesInfoReadScenario <scenario> <log file>` the fixture backend fails the reads of the photo
        /// details as the scenario says and appends the node ID of every read to the log file, so a UI test counts the
        /// reads of the photo that it opened. `slowFirstReadFails`: the first read of a photo waits three seconds and
        /// fails. `firstReadFails`: the first read fails at once. `firstThreeReadsFail`: the first three reads fail at
        /// once. Every later read answers.
        nonisolated static var infoReadScenario: (name: String, log: URL)? {
            guard isRequested else { return nil }
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-EncryptedMemoriesInfoReadScenario"),
                arguments.indices.contains(index + 2)
            else { return nil }
            return (arguments[index + 1], URL(fileURLWithPath: arguments[index + 2]))
        }

        static var libraryLoadScenario: String? {
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-EncryptedMemoriesLibraryLoadFixture"),
                arguments.indices.contains(index + 1)
            else { return nil }
            return arguments[index + 1]
        }

        /// Dark with `-EncryptedMemoriesDarkAppearance`, so a UI test can render both appearances. XCTest on iOS has
        /// no appearance switch.
        nonisolated static var preferredColorScheme: ColorScheme? {
            isRequested && ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDarkAppearance") ? .dark : nil
        }

        /// Installs the fixture account. The session model skips the saved account in a UI test and keeps checking
        /// until then, so nothing replaces the fixture session afterward.
        static func installFixtureIfRequested(into runtime: MobileAccountRuntime) async {
            guard isRequested, fixture == nil else { return }
            UIKitTimelineScrollDateLabelTesting.exposesLabel = ProcessInfo.processInfo.arguments.contains(
                UIKitTimelineScrollDateLabelTesting.launchArgument)
            // The owner can inspect the long library without resetting saved preferences.
            if !usesLargeGridFixture {
                UserDefaults.standard.removeObject(forKey: AppSettingsKey.gridLevels)
                UserDefaults.standard.removeObject(forKey: AppSettingsKey.blurAppPreview)
                UserDefaults.standard.removeObject(forKey: AppSettingsKey.removeLocationWhenSharing)
                UserDefaults.standard.removeObject(forKey: AppSettingsKey.mapAndPlacesEnabled)
                UserDefaults.standard.removeObject(forKey: AppSettingsKey.backupUsesMobileData)
                UserDefaults.standard.removeObject(forKey: AppSettingsKey.widgetsEnabled)
                // The fixture account starts without a seen record and without hidden memories, in an account
                // directory that holds them.
                let account = LibraryDatabaseLocation.prepareAccountDirectory(uid: MobileSignedInFixture.accountUID)
                for name in [OnThisDaySealedSeenStore.fileName, OnThisDaySealedHiddenStore.fileName] {
                    try? FileManager.default.removeItem(at: account.appendingPathComponent(name))
                }
            }
            guard
                let installed = try? await MobileSignedInFixture(
                    runtime: runtime,
                    itemsPerSection: libraryLoadScenario == nil || libraryLoadScenario == "later"
                        ? (usesLargeGridFixture || usesLargeDuplicatesFixture ? 600 : 36) : 0,
                    includesVideo: libraryLoadScenario == nil
                )
            else {
                // Without its fixture the test sees the sign-in screen, as at a start without a saved session.
                runtime.sessionModel.installIsolatedSession(nil)
                return
            }
            fixture = installed
            installed.install()
        }
    }

    /// Alternate between two disjoint sets of matches. The first is longer than one row of the Info.
    struct SimilarPhotosFixture: SimilarPhotoSearching {
        let visualSession: UInt64? = 0
        let isVisualIndexComplete = true
        func similarPhotoUIDs(to uid: PhotoUID, in library: TimelineSnapshot) async -> [PhotoUID] {
            let photos = library.items.filter { !$0.isVideo }
            let first = (photos.suffix(3) + photos.prefix(5).suffix(3)).map(\.uid)
            return first.contains(uid) ? photos.prefix(2).map(\.uid) : first
        }
    }
#endif
