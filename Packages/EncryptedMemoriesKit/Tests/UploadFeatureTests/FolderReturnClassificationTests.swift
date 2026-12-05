import Foundation
import PhotosCore
import Testing
import UploadCore

@testable import PhotoLibraryBackupAdapter

/// Issue #1175: returning watched-folder files to the backup queue must count a file that is
/// gone as done, but a file whose attributes cannot be read must keep its queue duty. The route
/// is the real one: `PendingGridSession.restore` -> coordinator `performQueueSync` -> the
/// pending file source, whose closure calls the real batch function
/// `FolderBackupCatalog.returnToBackup` that `App/FolderBackupController` also calls.
@Suite @MainActor struct FolderReturnClassificationTests {
    @Test func aMissingFileCountsAsDoneAndEntersNoQueue() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let gone = fixture.path("Watched/vanished.heic")
        let key = try fixture.seedDuty(for: gone, displayName: "vanished.heic")

        let session = try fixture.makeSession()
        #expect(await session.restore([key.localUID]))

        #expect(fixture.store.sourceState(for: key) == nil, "a file that is gone owes no queue duty")
        #expect(try fixture.queueRowCount(for: gone) == 0, "a file that is gone must not enter the queue")
        await session.close()
        await fixture.shutdown()
    }

    @Test func anUnreadableFileKeepsItsQueueDuty() async throws {
        if geteuid() == 0 {
            try Test.cancel("the unreadable fixture locks a directory with permissions, which root ignores")
        }
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let unreadable = try fixture.makeUnreadableFile("Watched/locked/secret.heic")
        let key = try fixture.seedDuty(for: unreadable, displayName: "secret.heic")

        let session = try fixture.makeSession()
        #expect(await session.restore([key.localUID]))

        let after = fixture.store.sourceState(for: key)
        #expect(after?.desired == .included, "a file that cannot be read stays included")
        #expect(
            after?.needsQueueSync == true,
            "a file whose attributes cannot be read must not count as returned to the backup")
        #expect(try fixture.queueRowCount(for: unreadable) == 0, "an unreadable file must not enter the queue")
        await session.close()
        await fixture.shutdown()
    }

    @Test func aReadableFileIsQueuedAgain() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let readable = try fixture.makeReadableFile("Watched/photo.heic", bytes: "readable-bytes")
        let key = try fixture.seedDuty(for: readable, displayName: "photo.heic")

        let session = try fixture.makeSession()
        #expect(await session.restore([key.localUID]))

        #expect(fixture.store.sourceState(for: key) == nil, "a queued file owes no queue duty")
        #expect(try fixture.queueRowCount(for: readable) == 1, "a readable file must enter the queue")
        await session.close()
        await fixture.shutdown()
    }

    @Test func aMixedBatchQueuesReadableFilesAndKeepsTheUnreadableDuty() async throws {
        if geteuid() == 0 {
            try Test.cancel("the unreadable fixture locks a directory with permissions, which root ignores")
        }
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let readable = try fixture.makeReadableFile("Watched/photo.heic", bytes: "readable-bytes")
        let gone = fixture.path("Watched/vanished.heic")
        let unreadable = try fixture.makeUnreadableFile("Watched/locked/secret.heic")
        let readableKey = try fixture.seedDuty(for: readable, displayName: "photo.heic")
        let goneKey = try fixture.seedDuty(for: gone, displayName: "vanished.heic")
        let unreadableKey = try fixture.seedDuty(for: unreadable, displayName: "secret.heic")

        let session = try fixture.makeSession()
        #expect(await session.restore([readableKey, goneKey, unreadableKey].map(\.localUID)))

        #expect(try fixture.queueRowCount(for: readable) == 1, "a readable file in a mixed batch is queued")
        #expect(try fixture.queueRowCount(for: gone) == 0, "a gone file in a mixed batch enters no queue")
        let after = fixture.store.sourceState(for: unreadableKey)
        #expect(after?.desired == .included, "an unreadable file in a mixed batch stays included")
        #expect(
            after?.needsQueueSync == true,
            "no partial success: the unreadable member of a mixed batch keeps its queue duty")
        // Each file settles on its own result, so the unreadable file does not hold back its siblings.
        #expect(
            fixture.store.sourceState(for: readableKey) == nil,
            "a queued sibling of an unreadable file owes no queue duty")
        #expect(
            fixture.store.sourceState(for: goneKey) == nil,
            "a gone sibling of an unreadable file owes no queue duty")
        await session.close()
        await fixture.shutdown()
    }

    /// Issue #1227: while the folder backup is shut down, no watched folder is known, so a returned
    /// file can be neither read nor proven outside. Every file keeps its queue duty, even one that
    /// exists and one that is gone, and nothing enters the queue.
    @Test func whileTheWatchedFoldersAreUnknownNoReturnedFileSettles() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let readable = try fixture.makeReadableFile("Watched/photo.heic", bytes: "readable-bytes")
        let gone = fixture.path("Watched/vanished.heic")
        let elsewhere = try fixture.makeReadableFile("Elsewhere/photo.heic", bytes: "elsewhere-bytes")
        let keys = try [
            fixture.seedDuty(for: readable, displayName: "photo.heic"),
            fixture.seedDuty(for: gone, displayName: "vanished.heic"),
            fixture.seedDuty(for: elsewhere, displayName: "photo.heic"),
        ]

        let session = try fixture.makeSession(scope: .unavailable)
        #expect(await session.restore(keys.map(\.localUID)))

        for key in keys {
            let after = fixture.store.sourceState(for: key)
            #expect(after?.desired == .included, "\(key.identifier) stays included")
            #expect(
                after?.needsQueueSync == true,
                "\(key.identifier) must not count as returned while no watched folder is known")
            #expect(try fixture.queueRowCount(for: key.identifier) == 0, "\(key.identifier) enters no queue")
        }
        await session.close()
        await fixture.shutdown()
    }

    /// Issue #1227: a registered folder that needs a new bookmark is not readable, but its files are
    /// still watched. They keep their queue duty; a readable sibling is queued and a path outside
    /// every registered folder settles.
    @Test func aFolderThatNeedsANewBookmarkKeepsTheDutyOfItsFiles() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let readable = try fixture.makeReadableFile("Watched/photo.heic", bytes: "readable-bytes")
        let renewal = try fixture.makeReadableFile("Renewal/photo.heic", bytes: "renewal-bytes")
        let outside = try fixture.makeReadableFile("Elsewhere/photo.heic", bytes: "elsewhere-bytes")
        let readableKey = try fixture.seedDuty(for: readable, displayName: "photo.heic")
        let renewalKey = try fixture.seedDuty(for: renewal, displayName: "photo.heic")
        let outsideKey = try fixture.seedDuty(for: outside, displayName: "photo.heic")

        let session = try fixture.makeSession(
            scope: WatchedFolderScope(
                readable: [URL(fileURLWithPath: fixture.path("Watched"))],
                registered: [fixture.path("Watched"), fixture.path("Renewal")]))
        #expect(await session.restore([readableKey, renewalKey, outsideKey].map(\.localUID)))

        #expect(fixture.store.sourceState(for: readableKey) == nil, "a queued file owes no queue duty")
        #expect(try fixture.queueRowCount(for: readable) == 1, "a file in a readable folder is queued")
        let after = fixture.store.sourceState(for: renewalKey)
        #expect(after?.desired == .included, "a file of a folder that needs a new bookmark stays included")
        #expect(
            after?.needsQueueSync == true,
            "a file of a folder that needs a new bookmark must not count as outside the watched folders")
        #expect(try fixture.queueRowCount(for: renewal) == 0, "an unreadable folder's file enters no queue")
        #expect(fixture.store.sourceState(for: outsideKey) == nil, "a path outside every registered folder is done")
        #expect(try fixture.queueRowCount(for: outside) == 0, "a path outside the folders enters no queue")
        await session.close()
        await fixture.shutdown()
    }

    @Test func anEmptyRestoreTouchesNoFileSource() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let counter = CallCounter()
        let session = try fixture.makeSession(callCounter: counter)

        #expect(await session.restore([]))

        #expect(counter.calls == 0, "an empty restore must not call the file source")
        #expect(try fixture.queueRowCount(for: fixture.path("Watched/photo.heic")) == 0)
        await session.close()
        await fixture.shutdown()
    }

    /// The restore recheck of a watched-folder file whose folder source never opened (`files == nil`,
    /// e.g. the folder queue store failed to open while the shared pending store still holds the row):
    /// the file cannot be proven returned, so the session must answer its fail-closed `.unreadable`,
    /// which keeps the queue duty (`needs_queue_sync`) instead of settling the row as done. A default
    /// of `.completed` here would durably retire the row of a file that never returned to the backup.
    @Test func aFileRestoreRecheckWithoutAFolderSourceKeepsTheQueueDuty() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let gone = fixture.path("Watched/vanished.heic")
        let key = PendingSourceKey(kind: .fileURL, identifier: gone)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let remote = PhotoUID(volumeID: "vol", nodeID: "restored-folder-photo")
        #expect(
            fixture.store.recordHandoff(
                PendingHandoff(
                    key: key, revision: .init(rawValue: 1), remote: remote, kind: .uploaded,
                    createdAt: date)) == .recorded)
        let excluded = try #require(
            fixture.store.exclude([PendingExclusionRequest(key: key, presentation: nil, remote: remote)], at: date))
        for state in excluded {
            #expect(
                fixture.store.completeEffect(.remoteTrash, for: state.key, generation: state.generation, at: date))
        }

        // The session without a folder source runs the same recheck for the file row, and the
        // fail-closed answer keeps the duty: the row stays owed, never settled as done.
        let session = try #require(
            PendingGridSession(store: fixture.store, photoBackup: fixture.controller, remote: NoRemoteEffects()))
        let result = await session.restoreSources(ofRemote: [remote])
        #expect(result.outcomes[key] != .completed, "an unprovable return never counts as done")

        let after = try #require(fixture.store.sourceState(for: key), "the owed row survives the recheck")
        #expect(after.desired == .included, "the file stays included and owes its queue duty")
        #expect(after.needsQueueSync, "without proof of the return the duty survives the recheck")
        #expect(after.remote == remote)
        await session.close()
        await fixture.shutdown()
    }

    /// A read failure that is neither missing nor permission must not count as done either.
    /// A file name longer than the filesystem allows (ENAMETOOLONG) is such a failure: no such
    /// file can exist, yet the read failure classifies as transient, not missing.
    @Test func aTransientReadFailureKeepsItsQueueDuty() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let unreachable = fixture.makeUnreachableLongPath()

        let outcome = FolderBackupCatalog.returnOutcome(for: URL(fileURLWithPath: unreachable))
        var transient = false
        if case .unreadable(.transient) = outcome { transient = true }
        #expect(transient, "an unreachable long name must classify as transient, not gone: \(outcome)")

        let key = try fixture.seedDuty(for: unreachable, displayName: "long-name.heic")
        let session = try fixture.makeSession()
        #expect(await session.restore([key.localUID]))

        let after = fixture.store.sourceState(for: key)
        #expect(after?.desired == .included, "a transient read failure stays included")
        #expect(
            after?.needsQueueSync == true,
            "a transient read failure must not count as returned to the backup")
        await session.close()
        await fixture.shutdown()
    }

    /// When the queue itself cannot be read, nothing counts as returned and every duty stays.
    @Test func aBrokenQueueKeepsTheQueueDutyOfEveryFile() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let readable = try fixture.makeReadableFile("Watched/photo.heic", bytes: "readable-bytes")
        let key = try fixture.seedDuty(for: readable, displayName: "photo.heic")
        fixture.queueStore.close()

        let session = try fixture.makeSession()
        #expect(await session.restore([key.localUID]))

        let after = fixture.store.sourceState(for: key)
        #expect(after?.desired == .included, "a file that could not be enqueued stays included")
        #expect(
            after?.needsQueueSync == true,
            "a file that could not be enqueued must not count as returned to the backup")
        await session.close()
        await fixture.shutdown()
    }

    /// An empty batch is done without touching the queue, as the coordinator's empty guard keeps.
    @Test func anEmptyBatchCountsAsDoneWithoutEnqueueingAnything() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }

        let batch = await FolderBackupCatalog.returnToBackup(
            paths: [],
            scope: fixture.watchedScope,
            engine: fixture.engine)

        #expect(batch == FolderBackupCatalog.ReturnBatch(returnedPaths: [], queuedCount: 0))
        #expect(try fixture.queueRowCount(for: fixture.path("Watched/photo.heic")) == 0)
        await fixture.shutdown()
    }

    /// A path outside every registered folder cannot reach a file the person no longer shared;
    /// it needs nothing and counts as done.
    @Test func aPathOutsideTheWatchedFoldersCountsAsDone() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }

        let batch = await FolderBackupCatalog.returnToBackup(
            paths: ["/outside/watched/photo.heic"],
            scope: fixture.watchedScope,
            engine: fixture.engine)

        #expect(
            batch == FolderBackupCatalog.ReturnBatch(returnedPaths: ["/outside/watched/photo.heic"], queuedCount: 0))
        #expect(try fixture.queueRowCount(for: "/outside/watched/photo.heic") == 0)
        await fixture.shutdown()
    }

    /// Issue #1227: a registered folder without a known path could hold any path, so no path that
    /// the app cannot read counts as outside.
    @Test func aRegisteredFolderWithoutAKnownPathProvesNoPathOutside() {
        let scope = WatchedFolderScope(readable: [URL(fileURLWithPath: "/Volumes/A")], registered: ["/Volumes/A", "?"])

        #expect(scope.location(ofPath: "/Volumes/B/photo.heic") == .unavailable)
        #expect(
            scope.location(ofPath: "/Volumes/A/photo.heic") == .readable(URL(fileURLWithPath: "/Volumes/A/photo.heic")))
    }

    /// Issue #1227: a folder registry that could not be read proves no path outside; a readable
    /// folder stays readable.
    @Test func anUnreadableFolderRegistryProvesNoPathOutside() {
        let scope = WatchedFolderScope(readable: [URL(fileURLWithPath: "/Volumes/A")], registered: nil)

        #expect(scope.location(ofPath: "/Volumes/B/photo.heic") == .unavailable)
        #expect(
            scope.location(ofPath: "/Volumes/A/photo.heic") == .readable(URL(fileURLWithPath: "/Volumes/A/photo.heic")))
    }

    /// Issue #1227 and #1583: only a saved empty list is a known empty registry, which the app saves when the person
    /// removes the last folder. A missing value, for example after the settings were reset, and a saved value of
    /// another type leave the registry unknown.
    @Test func aDamagedOrMissingFolderListLeavesTheRegistryUnknown() {
        let bookmark = Data("bookmark".utf8)

        #expect(WatchedFolderScope.registeredBookmarks(storedValue: nil) == nil)
        #expect(WatchedFolderScope.registeredBookmarks(storedValue: [Data]()) == [])
        #expect(WatchedFolderScope.registeredBookmarks(storedValue: [bookmark]) == [bookmark])
        #expect(WatchedFolderScope.registeredBookmarks(storedValue: "damaged") == nil)
        #expect(WatchedFolderScope.registeredBookmarks(storedValue: [bookmark, "damaged"] as [Any]) == nil)
    }

    /// Issue #1628: another drive is at the path of a readable folder now. Its files are not readable for the pending
    /// grid, the viewer or the export, and a path in the folder is unavailable, never outside, also when the folder
    /// list does not hold the folder. A volume that cannot be read counts the same. On the recorded volume the folder
    /// is readable; a folder without a recorded volume is readable at its path.
    @Test func aReadableFolderOnAnotherDriveIsNeitherReadableNorOutside() {
        let folder = URL(fileURLWithPath: "/Volumes/CARD/DCIM")
        let file = "/Volumes/CARD/DCIM/IMG_0001.JPG"
        let scope = WatchedFolderScope(readable: [folder], registered: [], volumes: [folder: "DRIVE-A"])

        for volume in ["DRIVE-B", nil] {
            #expect(scope.readableURL(forPath: file, volumeAt: { _ in volume }) == nil, "\(String(describing: volume))")
            #expect(scope.location(ofPath: file, volumeAt: { _ in volume }) == .unavailable)
        }
        #expect(scope.readableURL(forPath: file) == nil, "a reader that never answers reads nothing")
        #expect(scope.readableURL(forPath: file, volumeAt: { _ in "DRIVE-A" }) == URL(fileURLWithPath: file))
        #expect(scope.location(ofPath: file, volumeAt: { _ in "DRIVE-A" }) == .readable(URL(fileURLWithPath: file)))
        #expect(scope.location(ofPath: "/Volumes/OTHER/IMG.JPG", volumeAt: { _ in "DRIVE-B" }) == .outside)

        let older = WatchedFolderScope(readable: [folder], registered: [folder.path])
        #expect(older.readableURL(forPath: file, volumeAt: { _ in "DRIVE-B" }) == URL(fileURLWithPath: file))
    }

    /// Issue #1628: the person returns two files of a folder whose path is on another drive now. One of them does not
    /// exist there. Neither counts as returned, neither is read or queued, and both keep their duty. On the recorded
    /// drive the missing file counts as gone and the other one is queued, as before.
    @Test func aFolderOnAnotherDriveAtItsPathNeitherReturnsNorReadsItsFiles() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let present = try fixture.makeReadableFile("Watched/photo.heic", bytes: "bytes of another drive")
        let missing = fixture.path("Watched/only-on-drive-a.heic")
        let watched = URL(fileURLWithPath: fixture.path("Watched"))
        let scope = WatchedFolderScope(readable: [watched], registered: [watched.path], volumes: [watched: "DRIVE-A"])

        for volume in ["DRIVE-B", nil] {
            let batch = await FolderBackupCatalog.returnToBackup(
                paths: [present, missing], scope: scope, volumeAt: { _ in volume }, engine: fixture.engine)

            #expect(batch == FolderBackupCatalog.ReturnBatch(returnedPaths: [], queuedCount: 0))
            #expect(try fixture.queueRowCount(for: present) == 0)
        }

        let batch = await FolderBackupCatalog.returnToBackup(
            paths: [present, missing], scope: scope, volumeAt: { _ in "DRIVE-A" }, engine: fixture.engine)

        #expect(batch == FolderBackupCatalog.ReturnBatch(returnedPaths: [present, missing], queuedCount: 1))
        #expect(try fixture.queueRowCount(for: present) == 1)
        await fixture.shutdown()
    }

    /// Issue #1641: another registered folder recorded card A at the path where card B is now. "Return to backup"
    /// counts no file as returned or gone, reads none and queues none; the file is not readable and its place is
    /// unavailable. With card A at the path, the missing file counts as gone and the other one is queued.
    @Test func aPathThatAnotherFoldersCardHoldsNeitherReturnsNorReadsItsFiles() async throws {
        var fixture = try ReturnFixture()
        defer { fixture.remove() }
        let present = try fixture.makeReadableFile("Watched/photo.heic", bytes: "bytes of card B")
        let missing = fixture.path("Watched/only-on-card-a.heic")
        let watched = URL(fileURLWithPath: fixture.path("Watched"))
        let scope = WatchedFolderScope(
            readable: [watched], registered: [watched.path], registeredVolumes: [watched.path: "CARD-A"])

        for volume in ["CARD-B", nil] {
            #expect(scope.readableURL(forPath: present, volumeAt: { _ in volume }) == nil)
            #expect(scope.location(ofPath: present, volumeAt: { _ in volume }) == .unavailable)
            let batch = await FolderBackupCatalog.returnToBackup(
                paths: [present, missing], scope: scope, volumeAt: { _ in volume }, engine: fixture.engine)

            #expect(batch == FolderBackupCatalog.ReturnBatch(returnedPaths: [], queuedCount: 0))
            #expect(try fixture.queueRowCount(for: present) == 0)
        }

        let batch = await FolderBackupCatalog.returnToBackup(
            paths: [present, missing], scope: scope, volumeAt: { _ in "CARD-A" }, engine: fixture.engine)

        #expect(batch == FolderBackupCatalog.ReturnBatch(returnedPaths: [present, missing], queuedCount: 1))
        await fixture.shutdown()
    }

    /// A folder root matches whole path components only: `/Volumes/A2` is not inside `/Volumes/A`.
    @Test func aSiblingFolderWithTheSamePrefixIsOutside() {
        let scope = WatchedFolderScope(readable: [], registered: ["/Volumes/A"])

        #expect(scope.location(ofPath: "/Volumes/A2/photo.heic") == .outside)
        #expect(scope.location(ofPath: "/Volumes/A/photo.heic") == .unavailable)
        #expect(scope.readableURL(forPath: "/Volumes/A/photo.heic") == nil)
    }
}

/// Drives the real batch function of the package (`FolderBackupCatalog.returnToBackup`) with the
/// real `WatchedFolderScope`. The host only supplies the folder lists; no host code is mirrored here.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }
    func add() { lock.withLock { _calls += 1 } }
}

@MainActor
private struct ReturnFixture {
    let suite = "folder-return-classification-\(UUID().uuidString)"
    let defaults: UserDefaults
    let root: String
    let store: PendingBackupManifestStore
    let controller: PhotoLibraryBackupController
    let queueStore: UploadBackupSyncQueueManifestStore
    let stateStore: UploadBackupStateManifestStore
    let engine: UploadBackupSyncEngine
    private var lockedDirectory: String?

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = directory.path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: directory.path + "/Watched"), withIntermediateDirectories: true)
        store = try #require(PendingGridSession.openStore(accountDataDirectory: directory, policy: .conservative))
        controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
            identityResolver: nil,
            uploader: MockUploader(),
            pendingStore: store,
            requiresPendingStore: true)
        queueStore = try #require(
            UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("files.sqlite")))
        stateStore = try #require(
            UploadBackupStateManifestStore(
                url: directory.appendingPathComponent(UploadBackupStateManifestStore.databaseFileName)))
        engine = UploadBackupSyncEngine(preflight: UploadBackupPreflightIndex(store: stateStore), queue: queueStore)
    }

    /// The standardized path of one watched file; the same string is the source key's identifier.
    func path(_ relativePath: String) -> String { root + "/" + relativePath }

    func makeReadableFile(_ relativePath: String, bytes: String) throws -> String {
        let path = self.path(relativePath)
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes.utf8).write(to: url)
        return path
    }

    /// Attribute reads of this file fail with Cocoa 257 (POSIX EACCES) for the current user.
    mutating func makeUnreadableFile(_ relativePath: String) throws -> String {
        let path = try makeReadableFile(relativePath, bytes: "unreadable-bytes")
        let container = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: container)
        lockedDirectory = container
        return path
    }

    /// Attribute reads of this path fail with Cocoa 258 (POSIX ENAMETOOLONG) for the current
    /// user: neither missing nor permission denied. No file with such a name can exist.
    func makeUnreachableLongPath() -> String {
        path("Watched/\(String(repeating: "a", count: 300)).heic")
    }

    /// Seeds one excluded file source whose queue-sync duty is owed, as `store.include` on restore sees it.
    func seedDuty(for path: String, displayName: String) throws -> PendingSourceKey {
        let key = PendingSourceKey(kind: .fileURL, identifier: path)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let excluded = try #require(
            store.exclude(
                [
                    .init(
                        key: key,
                        presentation: .init(captureTime: date, mediaType: "image/heic", displayName: displayName),
                        remote: nil, revision: .init(rawValue: 1))
                ], at: date))
        for state in excluded {
            #expect(store.completeEffect(.queueSync, for: state.key, generation: state.generation, at: date))
        }
        return key
    }

    /// The watched folders of most tests: `Watched` is registered and readable.
    var watchedScope: WatchedFolderScope {
        WatchedFolderScope(readable: [URL(fileURLWithPath: path("Watched"))], registered: [path("Watched")])
    }

    func makeSession(callCounter: CallCounter? = nil, scope: WatchedFolderScope? = nil) throws -> PendingGridSession {
        let engine = self.engine
        let scope = scope ?? watchedScope
        let counter = callCounter
        let files = PendingFileSource(
            queue: queueStore,
            metadata: AllFilesMetadata(),
            removeFromBackup: { _ in true },
            returnToBackup: { paths in
                counter?.add()
                return await FolderBackupCatalog.returnToBackup(
                    paths: paths,
                    scope: scope,
                    engine: engine
                ).returnedPaths
            })
        return try #require(
            PendingGridSession(store: store, photoBackup: controller, remote: NoRemoteEffects(), files: files))
    }

    /// The queue states that mean a row is still work the queue can run: freshly discovered or
    /// enqueued, in flight, or awaiting reconciliation. Every other state already settled and
    /// proves nothing about a restore.
    private static let runnablePendingStates: Set<UploadBackupSyncQueueState> = [
        .discovered, .checking, .hashing, .duplicateChecking,
        .queuedForUpload, .uploading, .finalizing, .needsRemoteReconciliation,
    ]

    /// Counts the queue rows of one file, and only rows that are runnable pending work. A row
    /// that already settled (backed up, a permanent failure, a dismissed failure) fails the test:
    /// it would satisfy a count without proving the file is queued.
    func queueRowCount(for path: String) throws -> Int {
        let rows = try queueStore.decisionRows(kind: .fileURL, identifiers: [path])
        for row in rows {
            #expect(
                Self.runnablePendingStates.contains(row.state),
                "queue row is not runnable pending work: \(row.state)")
        }
        return rows.count
    }

    func shutdown() async {
        await controller.shutdown()
        store.close()
        queueStore.close()
        stateStore.close()
    }

    mutating func remove() {
        if let lockedDirectory {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDirectory)
        }
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: root))
    }
}
