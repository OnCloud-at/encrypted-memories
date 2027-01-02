import Foundation
import Testing

@testable import PhotosCore

@MainActor struct IntroductionsTests {
    private let midnight = Date(timeIntervalSinceReferenceDate: 0)
    private func withInstallation(_ run: (UserDefaults) -> Void) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        run(defaults)
    }

    @Test func firstSignInReplacesWelcomeWithTheSameTourEvenWithASavedSession() throws {
        try withInstallation { defaults in
            let history = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
            #expect(history.offer(session: .signedOut, external: false) == .welcome)
            #expect(history.offer(session: .signedOut, external: true) == nil)
            #expect(history.offer(session: .restoring, external: false) == nil)
            history.signedIn(at: midnight)
            #expect(history.offer(session: .usable, external: false, libraryReady: true) == .release)
            #expect(history.offer(session: .signedOut, external: false) == nil)
            let pending = Introductions(release: 1, defaults: defaults, existingLibrary: { true })
            #expect(pending.offer(session: .signedOut, external: false) == nil)
            #expect(pending.offer(session: .usable, external: false, libraryReady: true) == .release)
            #expect(pending.isFirstTour)
            pending.releaseAppeared()
            let reopened = Introductions(release: 1, defaults: defaults, existingLibrary: { true })
            reopened.signedIn(at: midnight)
            #expect(reopened.offer(session: .usable, external: false, libraryReady: true) == nil)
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
            #expect(history.offer(session: .signedOut, external: false) == .welcome)
        }

        let database = LibraryDatabaseLocation.databaseURL(uid: "existing-account", in: base)
        try manager.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: database)
        try withInstallation { defaults in
            let history = Introductions(
                release: 1, defaults: defaults, existingLibrary: { Introductions.hasLibrary(in: base) })
            #expect(history.offer(session: .signedOut, external: false) == nil)
            history.signedIn(at: midnight)
            #expect(history.offer(session: .usable, external: false, libraryReady: true) == .release)
        }
    }

    @Test func anUnreadableLibraryIsNeitherAnUpdateNorANewInstall() throws {
        try withInstallation { defaults in
            let history = Introductions(release: 1, defaults: defaults, existingLibrary: { nil })
            #expect(history.offer(session: .signedOut, external: false) == nil)
            history.signedIn(at: midnight)
            #expect(history.offer(session: .usable, external: false, libraryReady: true) == nil)
            #expect(defaults.object(forKey: Introductions.key) == nil)
        }
    }

    @Test func anUpgradeTakesPriorityAndRecordsOnlyTheVisiblePage() throws {
        try withInstallation { defaults in
            let history = Introductions(release: 1, defaults: defaults, existingLibrary: { true })
            history.signedIn(at: midnight)
            #expect(history.offer(session: .usable, external: true, libraryReady: true) == .release)
            #expect(history.offer(session: .usable, external: false) == nil)
            #expect(history.offer(session: .restoring, external: false, libraryReady: true) == nil)
            let firstWindow = UUID()
            let otherWindow = UUID()
            #expect(history.claimRelease(for: firstWindow))
            #expect(!history.claimRelease(for: otherWindow))
            history.closeRelease(for: otherWindow)
            #expect(!history.claimRelease(for: otherWindow))
            history.closeRelease(for: firstWindow)
            #expect(history.claimRelease(for: otherWindow))
            let restart = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
            #expect(restart.offer(session: .usable, external: false, libraryReady: true) == .release)
            #expect(!restart.isFirstTour)
            #expect(restart.claimRelease(for: firstWindow))
            restart.releaseAppeared()
            #expect(!restart.releaseTakesPriority)
            restart.closeRelease(for: firstWindow)
            let restored = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
            #expect(restored.offer(session: .usable, external: false, libraryReady: true) == nil)
            #expect(restored.offer(session: .signedOut, external: false) == nil)
        }
    }

    @Test func onlyANewPageCanIntroduceAnotherRelease() throws {
        try withInstallation { defaults in
            let initial = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
            initial.signedIn(at: midnight)
            initial.releaseAppeared()
            let next = Introductions(release: 2, defaults: defaults, existingLibrary: { true })
            #expect(next.offer(session: .usable, external: false, libraryReady: true) == .release)
            #expect(!next.isFirstTour)
            next.releaseAppeared()
            let reopened = Introductions(release: 2, defaults: defaults, existingLibrary: { false })
            #expect(reopened.offer(session: .usable, external: false, libraryReady: true) == nil)
        }
    }

    @Test func oneCardAtATimeStaysUntilItIsFinished() throws {
        try withInstallation { defaults in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let nextDay = midnight.addingTimeInterval(86_400)
            @MainActor func card(
                _ history: Introductions, off: Bool?, people: Bool, at now: Date
            ) -> Introductions.Card? {
                history.card(now: now, calendar: calendar, offersBackup: { off }, hasPeople: { people })
            }
            let history = Introductions(release: 1, defaults: defaults, existingLibrary: { true })
            #expect(card(history, off: true, people: true, at: nextDay) == nil, "nobody signed in")
            history.signedIn(at: midnight)
            #expect(card(history, off: true, people: true, at: midnight.addingTimeInterval(86_399)) == .people)
            #expect(card(history, off: true, people: true, at: nextDay) == .backup, "backup comes first")
            #expect(card(history, off: nil, people: true, at: nextDay) == nil, "no card while backup is unknown")
            #expect(card(history, off: false, people: true, at: nextDay) == .people)

            history.finish(.backup)
            let reopened = Introductions(release: 1, defaults: defaults, existingLibrary: { true })
            #expect(card(reopened, off: true, people: true, at: nextDay) == .people)
            reopened.finish(.people)
            // A later release records its page without forgetting the finished cards.
            let next = Introductions(release: 2, defaults: defaults, existingLibrary: { true })
            next.releaseAppeared()
            let last = Introductions(release: 2, defaults: defaults, existingLibrary: { true })
            var reads = 0
            #expect(
                last.card(
                    now: nextDay, calendar: calendar,
                    offersBackup: {
                        reads += 1
                        return true
                    },
                    hasPeople: {
                        reads += 1
                        return true
                    }) == nil)
            #expect(reads == 0, "a finished card reads nothing")
        }
    }
}
