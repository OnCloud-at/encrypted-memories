import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

/// The result of the scope recovery purge reaches the caller. A busy entry is a failure that is counted, stays pending
/// and is retried, so the recovery never reports success on a partly purged account directory.
@Suite struct ScopeRecoveryPurgeResultTests {
    private struct World {
        let root: URL
        let policy: ProtonDriveBackendPolicy
        let uid = UUID().uuidString
        let defaults: UserDefaults
        private let suite: String
        var suiteName: String { suite }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("scope-recovery-result-\(UUID().uuidString)", isDirectory: true)
            policy = ProtonDriveBackendPolicy(
                sdkCacheDirectory: root.appendingPathComponent("sdk", isDirectory: true),
                libraryDatabaseBaseDirectory: root.appendingPathComponent("library", isDirectory: true))
            suite = "scope-recovery-result-\(UUID().uuidString)"
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: policy.sdkCacheDirectory, withIntermediateDirectories: true)
        }

        var accountDirectory: URL {
            LibraryDatabaseLocation.accountDirectory(uid: uid, in: policy.libraryDatabaseBaseDirectory)
        }

        var databaseURL: URL {
            LibraryDatabaseLocation.databaseURL(uid: uid, in: policy.libraryDatabaseBaseDirectory)
        }

        var busyEntry: URL { accountDirectory.appendingPathComponent("busy", isDirectory: true) }

        /// An entry that the purge cannot remove: a directory without write permission holds a file.
        func makeAccountDirectoryWithABusyEntry() throws {
            LibraryDatabaseLocation.prepareAccountDirectory(uid: uid, in: policy.libraryDatabaseBaseDirectory)
            try Data([1]).write(to: databaseURL)
            try FileManager.default.createDirectory(at: busyEntry, withIntermediateDirectories: true)
            try Data([1]).write(to: busyEntry.appendingPathComponent("file"))
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: busyEntry.path)
        }

        /// The start of a recovery: from here a stop anywhere leaves the purge pending.
        func startRecovery() {
            ProtonDriveBackendFactory.markScopeRecoveryStarted(uid: uid, defaults: defaults)
        }

        func releaseTheBusyEntry() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: busyEntry.path)
        }

        func cleanUp() {
            releaseTheBusyEntry()
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @Test func aBusyEntryFailsThePurgeCountsItAndLeavesItPending() throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        world.startRecovery()
        let before = PhotoDiagnostics.shared.counter("scopeRecovery.purgeIncomplete")

        let purged = ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(!purged)
        #expect(PhotoDiagnostics.shared.counter("scopeRecovery.purgeIncomplete") == before + 1)
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        // The rest was purged all the same.
        #expect(!FileManager.default.fileExists(atPath: world.databaseURL.path))
    }

    @Test func aRecoveryThatStopsBeforeThePurgeLeavesTheMarkerAndTheNextOpeningPurges() throws {
        let world = try World()
        defer { world.cleanUp() }
        LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: world.databaseURL)
        let name = try #require(SDKMetadataStore.metadataFileNames(uid: world.uid).first)
        let metadata = world.policy.sdkCacheDirectory.appendingPathComponent(name)
        try Data([1]).write(to: metadata)

        // The recovery started and stopped (a quit or a crash) before the purge ran.
        world.startRecovery()
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(FileManager.default.fileExists(atPath: world.databaseURL.path))

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(!FileManager.default.fileExists(atPath: world.databaseURL.path))
        #expect(!FileManager.default.fileExists(atPath: metadata.path))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func theRetryKeepsTheKeepListAndDeletesTheLibraryDatabase() throws {
        let world = try World()
        defer { world.cleanUp() }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(
            uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        let kept = directory.appendingPathComponent(OnThisDaySealedHiddenStore.fileName)
        try Data([1]).write(to: kept)
        try Data([1]).write(to: world.databaseURL)
        world.startRecovery()

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(!FileManager.default.fileExists(atPath: world.databaseURL.path))
    }

    @Test func theStartOfARecoveryMarksOnlyItsOwnSession() throws {
        let world = try World()
        defer { world.cleanUp() }
        let other = UUID().uuidString

        world.startRecovery()

        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: other, defaults: world.defaults))
    }

    @Test func aPartialPurgeLeavesTheMarkerEvenWhenTheCallerNeverMarkedTheStart() throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))

        #expect(
            !ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))

        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        // The next opening runs the purge again and fails while the entry stays.
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) {
            try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
                uid: world.uid, policy: world.policy, defaults: world.defaults)
        }
    }

    @Test func aCompletePurgeSucceedsAndLeavesNothingPending() throws {
        let world = try World()
        defer { world.cleanUp() }
        LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(
            to: LibraryDatabaseLocation.databaseURL(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory))
        world.startRecovery()
        let before = PhotoDiagnostics.shared.counter("scopeRecovery.purgeIncomplete")

        #expect(
            ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))

        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(PhotoDiagnostics.shared.counter("scopeRecovery.purgeIncomplete") == before)
    }

    @Test func anAccountWithoutDataIsPurgedWithoutFailure() throws {
        let world = try World()
        defer { world.cleanUp() }

        #expect(
            ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func aBusySdkMetadataFileFailsThePurge() throws {
        let world = try World()
        defer { world.cleanUp() }
        let name = try #require(SDKMetadataStore.metadataFileNames(uid: world.uid).first)
        try Data([1]).write(to: world.policy.sdkCacheDirectory.appendingPathComponent(name))
        world.startRecovery()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: world.policy.sdkCacheDirectory.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: world.policy.sdkCacheDirectory.path)
        }

        #expect(
            !ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func theNextOpeningRetriesAPendingPurgeUntilItSucceeds() throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        world.startRecovery()
        #expect(
            !ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))

        // Still busy: the opening fails and the purge stays pending.
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) {
            try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
                uid: world.uid, policy: world.policy, defaults: world.defaults)
        }
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))

        world.releaseTheBusyEntry()
        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(!FileManager.default.fileExists(atPath: world.busyEntry.path))
    }

    @Test func aMarkerLeftByACrashRetriesThePurgeInTheNextProcess() throws {
        let world = try World()
        defer { world.cleanUp() }
        LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        let leftover = LibraryDatabaseLocation.databaseURL(
            uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: leftover)
        // The crash came after the marker and before the purge: only the marker exists.
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: world.defaults)

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func withoutAPendingPurgeTheOpeningDeletesNothing() throws {
        let world = try World()
        defer { world.cleanUp() }
        LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        let database = LibraryDatabaseLocation.databaseURL(
            uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: database)

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(FileManager.default.fileExists(atPath: database.path))
    }

    @Test func aPendingPurgeOfOneAccountDoesNotTouchAnother() throws {
        let world = try World()
        defer { world.cleanUp() }
        let other = UUID().uuidString
        LibraryDatabaseLocation.prepareAccountDirectory(uid: other, in: world.policy.libraryDatabaseBaseDirectory)
        let otherDatabase = LibraryDatabaseLocation.databaseURL(
            uid: other, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: otherDatabase)
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: world.defaults)

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: other, policy: world.policy, defaults: world.defaults)

        #expect(FileManager.default.fileExists(atPath: otherDatabase.path))
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func theTeardownStepThrowsOnAPartialPurgeAndSucceedsOtherwise() async throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        world.startRecovery()

        await #expect(throws: ScopeRecoveryPurgeIncompleteError.self) {
            try await ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecoveryOrThrow(
                uid: world.uid, policy: world.policy, defaults: world.defaults)
        }

        world.releaseTheBusyEntry()
        try await ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecoveryOrThrow(
            uid: world.uid, policy: world.policy, defaults: world.defaults)
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    /// Guard for unchanged behavior: sign-out and the deletion of local data wipe the preferences domain, so the marker
    /// ends with the account. It also passes without the fix.
    @Test func theSignOutPurgeRequestRemovesThePendingMarker() throws {
        let world = try World()
        defer { world.cleanUp() }
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: world.defaults)

        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: world.defaults, persistentDomainName: world.suiteName)

        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func theMarkerHoldsOnlySessionIdentifiers() throws {
        let world = try World()
        defer { world.cleanUp() }
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: world.defaults)

        let stored = world.defaults.dictionaryRepresentation().filter { $0.key == ScopeRecoveryPurgeMarker.defaultsKey }
        #expect(stored.count == 1)
        #expect(stored[ScopeRecoveryPurgeMarker.defaultsKey] as? [String] == [world.uid])
    }

    @Test func theDiagnosticsKeyIsStaticAndExported() {
        // A counter outside this list never reaches the support report.
        PhotoDiagnostics.shared.increment("scopeRecovery.purgeIncomplete")
        #expect((PhotoDiagnostics.shared.supportSnapshot().counters["scopeRecovery.purgeIncomplete"] ?? 0) >= 1)
    }
}
