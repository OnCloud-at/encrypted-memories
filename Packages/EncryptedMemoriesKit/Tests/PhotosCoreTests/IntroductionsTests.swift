import Foundation
import Testing

@testable import PhotosCore

@MainActor struct IntroductionsTests {
    private let midnight = Date(timeIntervalSinceReferenceDate: 0)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func withInstallation(_ run: (UserDefaults) -> Void) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        run(defaults)
    }

    @Test func signingInEndsTheWelcomeEvenWhenTheKeychainSignsInAutomatically() throws {
        try withInstallation { defaults in
            let history = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
            #expect(history.offer(session: .signedOut, external: false, now: midnight) == .welcome)
            #expect(history.offer(session: .signedOut, external: true, now: midnight) == nil)
            #expect(history.offer(session: .restoring, external: false, now: midnight) == nil)
            history.signedIn(at: midnight)
            #expect(history.offer(session: .usable, external: false, libraryReady: true, now: midnight) == nil)
            #expect(history.offer(session: .signedOut, external: false, now: midnight) == nil)
        }
    }

    @Test func aLaunchLogAloneDoesNotMakeAnUpgrade() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = LibraryDatabaseLocation.rootDirectory(in: base)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        let log = try #require(BackgroundWorkLogFile.defaultFileURL).lastPathComponent
        try Data().write(to: root.appendingPathComponent(log))

        try withInstallation { defaults in
            let history = Introductions(
                release: 1, defaults: defaults, existingLibrary: { Introductions.hasLibrary(in: base) })
            #expect(history.offer(session: .signedOut, external: false, now: midnight) == .welcome)
        }

        let database = LibraryDatabaseLocation.databaseURL(uid: "existing-account", in: base)
        try manager.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: database)
        try withInstallation { defaults in
            let history = Introductions(
                release: 1, defaults: defaults, existingLibrary: { Introductions.hasLibrary(in: base) })
            #expect(history.offer(session: .signedOut, external: false, now: midnight) == nil)
            history.signedIn(at: midnight)
            #expect(history.offer(session: .usable, external: false, libraryReady: true, now: midnight) == .release)
        }
    }

    @Test func anUnreadableLibraryIsNeitherAnUpdateNorANewInstall() throws {
        try withInstallation { defaults in
            let history = Introductions(release: 1, defaults: defaults, existingLibrary: { nil })
            #expect(history.offer(session: .signedOut, external: false, now: midnight) == nil)
            history.signedIn(at: midnight)
            #expect(history.offer(session: .usable, external: false, libraryReady: true, now: midnight) == nil)
            #expect(defaults.object(forKey: Introductions.key) == nil)
        }
    }

    @Test func anUpgradeTakesPriorityAndRecordsOnlyTheVisiblePage() throws {
        try withInstallation { defaults in
            let history = Introductions(release: 1, defaults: defaults, existingLibrary: { true })
            history.signedIn(at: midnight)
            #expect(history.offer(session: .usable, external: true, libraryReady: true, now: midnight) == .release)
            #expect(history.offer(session: .usable, external: false, now: midnight) == nil)
            #expect(history.offer(session: .restoring, external: false, libraryReady: true, now: midnight) == nil)
            let firstWindow = UUID()
            let otherWindow = UUID()
            #expect(history.claimRelease(for: firstWindow))
            #expect(!history.claimRelease(for: otherWindow))
            history.closeRelease(for: otherWindow)
            #expect(!history.claimRelease(for: otherWindow))
            history.closeRelease(for: firstWindow)
            #expect(history.claimRelease(for: otherWindow))
            let restart = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
            #expect(restart.offer(session: .usable, external: false, libraryReady: true, now: midnight) == .release)
            #expect(restart.claimRelease(for: firstWindow))
            restart.releaseAppeared()
            #expect(!restart.releaseTakesPriority)
            restart.closeRelease(for: firstWindow)
            let restored = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
            #expect(restored.offer(session: .usable, external: false, libraryReady: true, now: midnight) == nil)
            #expect(restored.offer(session: .signedOut, external: false, now: midnight) == nil)
        }
    }

    @Test func onlyANewPageCanIntroduceAnotherRelease() throws {
        try withInstallation { defaults in
            Introductions(release: 1, defaults: defaults, existingLibrary: { false }).signedIn(at: midnight)
            let tomorrow = midnight.addingTimeInterval(86_400)
            let next = Introductions(release: 2, defaults: defaults, existingLibrary: { true })
            #expect(next.offer(session: .usable, external: false, libraryReady: true, now: tomorrow) == .release)
            next.releaseAppeared()
            let reopened = Introductions(release: 2, defaults: defaults, existingLibrary: { false })
            #expect(
                reopened.offer(
                    session: .usable, external: false, libraryReady: true, backupAvailableAndOff: true,
                    now: tomorrow, calendar: calendar) == .backup)
        }
    }

    @Test func backupWaitsForAnotherCalendarDayAndAnAvailableActionAcrossAccounts() throws {
        try withInstallation { defaults in
            let history = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
            history.signedIn(at: midnight.addingTimeInterval(-2))
            @MainActor func offer(_ seconds: TimeInterval, off: Bool) -> Introductions.Offer? {
                history.offer(
                    session: .usable, external: false, libraryReady: true, backupAvailableAndOff: off,
                    now: midnight.addingTimeInterval(seconds), calendar: calendar)
            }
            #expect(offer(-1, off: true) == nil)
            history.signedIn(at: midnight)
            #expect(offer(0, off: false) == nil)
            #expect(offer(0, off: true) == .backup)
            #expect(
                history.offer(
                    session: .usable, external: true, libraryReady: true, backupAvailableAndOff: true,
                    now: midnight, calendar: calendar) == nil)
        }
    }
}
