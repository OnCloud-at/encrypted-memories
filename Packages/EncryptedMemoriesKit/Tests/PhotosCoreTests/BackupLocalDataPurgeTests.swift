import XCTest

@testable import PhotosCore

/// Verifies that explicit sign-out arms the purge and failed cleanup remains pending.
final class BackupLocalDataPurgeTests: XCTestCase {
    private actor Gate {
        private var isOpen = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        suiteName = "purge-test-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeTempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "purge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: url.appendingPathComponent("queue.sqlite"))
        return url
    }

    func testPurgeRunsOnlyWhenArmedThenDisarms() throws {
        let root = try makeTempRoot()

        // An unarmed purge must not touch local data.
        XCTAssertFalse(BackupLocalDataPurge.purgeIfSignOutRequested(defaults: defaults, roots: [root]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path), "an un-armed purge must not delete anything")

        // Explicit sign-out arms the purge, which then purges and disarms.
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        XCTAssertTrue(BackupLocalDataPurge.purgeIfSignOutRequested(defaults: defaults, roots: [root]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "an armed purge removes the account root")

        // After disarming, a second teardown is a no-op.
        let root2 = try makeTempRoot()
        XCTAssertFalse(BackupLocalDataPurge.purgeIfSignOutRequested(defaults: defaults, roots: [root2]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root2.path))
    }

    @MainActor func testLogoutClearsPersistentDomainButRetainsRecoveryMarker() throws {
        let start = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
        start.signedIn(at: .distantPast)
        defaults.set("bookmark", forKey: "backup.folderBookmarks.v1")
        BackupLocalDataPurge.requestPurgeOnSignOut(
            defaults: defaults,
            persistentDomainName: suiteName
        )

        let next = Introductions(release: 1, defaults: defaults, existingLibrary: { false })
        XCTAssertNil(next.offer(session: .signedOut, external: false))
        XCTAssertNil(defaults.string(forKey: "backup.folderBookmarks.v1"))
        XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults))
    }

    func testSettingsResetClearsPreferencesAndHandsOffToOneResumablePurge() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        defaults.set(12345, forKey: "thumbnail.cachedBytes")
        defaults.set(true, forKey: "ml.enabled")
        XCTAssertFalse(
            BackupLocalDataPurge.prepareRequestedResetForLaunch(
                defaults: defaults, persistentDomainName: suiteName
            ))
        XCTAssertEqual(defaults.integer(forKey: "thumbnail.cachedBytes"), 12345)

        defaults.set(true, forKey: BackupLocalDataPurge.resetOnNextLaunchKey)
        XCTAssertTrue(
            BackupLocalDataPurge.prepareRequestedResetForLaunch(
                defaults: defaults, persistentDomainName: suiteName
            ))
        XCTAssertFalse(defaults.bool(forKey: BackupLocalDataPurge.resetOnNextLaunchKey))
        XCTAssertEqual(
            defaults.persistentDomain(forName: suiteName)?[BackupLocalDataPurge.resetOnNextLaunchKey] as? Bool,
            false
        )
        XCTAssertNil(defaults.object(forKey: "thumbnail.cachedBytes"))
        XCTAssertNil(defaults.object(forKey: "ml.enabled"))
        XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path), "Arming must not do UI-thread filesystem work")

        // A second launch must retain the already-armed transaction rather than clear its retry marker.
        XCTAssertFalse(
            BackupLocalDataPurge.prepareRequestedResetForLaunch(
                defaults: defaults, persistentDomainName: suiteName
            ))
        let claim = try XCTUnwrap(BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [root]))
        XCTAssertTrue(claim.perform(defaults: defaults).succeeded)
        XCTAssertFalse(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(defaults.object(forKey: BackupLocalDataPurge.resetOnNextLaunchKey) as? Bool, false)
    }

    func testFailedClaimKeepsPendingMarkerForNextLaunch() throws {
        let root = try makeTempRoot()
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        let claim = try XCTUnwrap(
            BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [root])
        )

        let result = claim.perform(
            defaults: defaults,
            completesRequestOnSuccess: true,
            removeItem: { _ in throw CocoaError(.fileWriteNoPermission) }
        )

        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.failedRoots, [root])
        XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testClaimWaitsForExplicitPerformanceAndCompletesMarker() throws {
        let root = try makeTempRoot()
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)

        let claim = try XCTUnwrap(
            BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [root])
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path), "claiming must not race open stores")
        let result = claim.perform(defaults: defaults)
        XCTAssertEqual(result.removedRoots, [root])
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertFalse(BackupLocalDataPurge.purgeIfSignOutRequested(defaults: defaults, roots: [root]))
    }

    private typealias MetadataFixture = (
        sandbox: URL, parent: URL, root: URL, otherRoot: URL, permissions: NSNumber
    )

    private func makeMetadataFixture() throws -> MetadataFixture {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("purge-metadata-\(UUID().uuidString)")
        let parent = sandbox.appendingPathComponent("Library/Application Support", isDirectory: true)
        let root = parent.appendingPathComponent("EncryptedMemories", isDirectory: true)
        let otherRoot = sandbox.appendingPathComponent("Library/Caches/EncryptedMemories", isDirectory: true)
        for directory in [root, otherRoot] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: directory.appendingPathComponent("queue.sqlite"))
        }
        let permissions = try XCTUnwrap(fm.attributesOfItem(atPath: parent.path)[.posixPermissions] as? NSNumber)
        return (sandbox, parent, root, otherRoot, permissions)
    }

    private func cleanUpMetadataFixture(_ fixture: MetadataFixture) {
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: fixture.permissions], ofItemAtPath: fixture.parent.path)
        } catch {
            XCTFail("Could not restore the owned account-root permission fixture")
        }
        do {
            try FileManager.default.removeItem(at: fixture.sandbox)
        } catch {
            XCTFail("Could not remove the restored UUID account-root fixture")
        }
    }

    func testUnreadableRootMetadataKeepsClaimPendingAndContinuesOtherRoots() throws {
        let fm = FileManager.default
        let fixture = try makeMetadataFixture()
        defer { cleanUpMetadataFixture(fixture) }
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        let claim = try XCTUnwrap(
            BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [fixture.root, fixture.otherRoot]))
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.parent.path)
        do {
            _ = try fm.attributesOfItem(atPath: fixture.root.path)
            XCTFail("Pre-read fixture did not cause the required metadata permission error")
            return
        } catch {
            guard let error = error as? CocoaError, error.code == .fileReadNoPermission else {
                XCTFail("Pre-read fixture caused an unexpected metadata error")
                return
            }
            print("605 account-root PRE probe: verified non-missing CocoaError.fileReadNoPermission")
        }

        let result = claim.perform(defaults: defaults)
        try fm.setAttributes([.posixPermissions: fixture.permissions], ofItemAtPath: fixture.parent.path)

        XCTAssertFalse(result.succeeded, "Uncertain pre-read absence must fail the account-root claim")
        XCTAssertEqual(result.failedRoots, [fixture.root])
        XCTAssertEqual(result.removedRoots, [fixture.otherRoot], "A refused root must not stop the other root")
        XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("queue.sqlite")), Data([1, 2, 3]))
        XCTAssertFalse(fm.fileExists(atPath: fixture.otherRoot.path))
    }

    func testUnverifiableAbsenceAfterRemovalKeepsClaimPendingAndContinuesOtherRoots() throws {
        let fm = FileManager.default
        let fixture = try makeMetadataFixture()
        defer { cleanUpMetadataFixture(fixture) }
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        let claim = try XCTUnwrap(
            BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [fixture.root, fixture.otherRoot]))
        var attempted: [URL] = []
        var observedError: CocoaError.Code?
        let result = claim.perform(
            defaults: defaults, completesRequestOnSuccess: true,
            removeItem: { root in
                attempted.append(root)
                guard root == fixture.root else {
                    try fm.removeItem(at: root)
                    return
                }
                try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.parent.path)
                do {
                    _ = try fm.attributesOfItem(atPath: fixture.root.path)
                    XCTFail("Post-removal fixture did not cause the required metadata permission error")
                } catch {
                    observedError = (error as? CocoaError)?.code
                    if observedError == .fileReadNoPermission {
                        print("605 account-root POST probe: verified non-missing CocoaError.fileReadNoPermission")
                    } else {
                        XCTFail("Post-removal fixture caused an unexpected metadata error")
                    }
                }
            })
        try fm.setAttributes([.posixPermissions: fixture.permissions], ofItemAtPath: fixture.parent.path)

        XCTAssertEqual(observedError, .fileReadNoPermission)
        XCTAssertEqual(attempted, [fixture.root, fixture.otherRoot])
        XCTAssertFalse(result.succeeded, "Unverifiable post-removal absence must fail the account-root claim")
        XCTAssertEqual(result.failedRoots, [fixture.root])
        XCTAssertEqual(result.removedRoots, [fixture.otherRoot])
        XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("queue.sqlite")), Data([1, 2, 3]))
        XCTAssertFalse(fm.fileExists(atPath: fixture.otherRoot.path))
    }

    func testRemovalFailureStillAttemptsOtherRootsAndRetainsClaim() throws {
        let fixture = try makeMetadataFixture()
        defer { cleanUpMetadataFixture(fixture) }
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        let claim = try XCTUnwrap(
            BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [fixture.root, fixture.otherRoot]))
        var attempted: [URL] = []
        let result = claim.perform(
            defaults: defaults, completesRequestOnSuccess: true,
            removeItem: { root in
                attempted.append(root)
                if root == fixture.root { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: root)
            })
        XCTAssertEqual(attempted, [fixture.root, fixture.otherRoot])
        XCTAssertEqual(result.failedRoots, [fixture.root])
        XCTAssertEqual(result.removedRoots, [fixture.otherRoot])
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("queue.sqlite")), Data([1, 2, 3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.otherRoot.path))
    }

    private func assertConfirmedMissing(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTFail("The owned root entry must be positively absent", file: file, line: line)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
    }

    private func verifyFinalAccountRootLink(pointsToExistingDirectory: Bool) throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("purge-final-link-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: sandbox) }
        let destination = sandbox.appendingPathComponent("outside-root", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let sentinel = destination.appendingPathComponent("must-survive")
        try Data([7]).write(to: sentinel)
        let root = sandbox.appendingPathComponent("account-root")
        try fm.createSymbolicLink(
            at: root,
            withDestinationURL: pointsToExistingDirectory ? destination : destination.appendingPathComponent("missing"))
        XCTAssertEqual(try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType, .typeSymbolicLink)
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        let claim = try XCTUnwrap(BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [root]))

        let result = claim.perform(defaults: defaults)

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.removedRoots, [root])
        XCTAssertTrue(result.failedRoots.isEmpty)
        XCTAssertFalse(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        try assertConfirmedMissing(root)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([7]))
    }

    func testFinalAccountRootLinkRemovesOnlyTheLink() throws {
        try verifyFinalAccountRootLink(pointsToExistingDirectory: true)
    }

    func testDanglingFinalAccountRootLinkIsRemovedAndVerifiedAbsent() throws {
        try verifyFinalAccountRootLink(pointsToExistingDirectory: false)
    }

    func testNoOpRemovalCannotCompleteClaimWhileTheRootRemains() throws {
        let fixture = try makeMetadataFixture()
        defer { cleanUpMetadataFixture(fixture) }
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        let claim = try XCTUnwrap(
            BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [fixture.root, fixture.otherRoot]))
        let result = claim.perform(
            defaults: defaults, completesRequestOnSuccess: true,
            removeItem: { root in
                if root != fixture.root { try FileManager.default.removeItem(at: root) }
            })
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.failedRoots, [fixture.root])
        XCTAssertEqual(result.removedRoots, [fixture.otherRoot])
        XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("queue.sqlite")), Data([1, 2, 3]))
        try assertConfirmedMissing(fixture.otherRoot)
    }

    func testRemovalErrorAfterRemovingRootStillKeepsClaimPending() throws {
        let fixture = try makeMetadataFixture()
        defer { cleanUpMetadataFixture(fixture) }
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        let claim = try XCTUnwrap(BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [fixture.root]))
        let result = claim.perform(
            defaults: defaults, completesRequestOnSuccess: true,
            removeItem: { root in
                try FileManager.default.removeItem(at: root)
                throw CocoaError(.fileWriteUnknown)
            })
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.failedRoots, [fixture.root])
        XCTAssertTrue(result.removedRoots.isEmpty)
        XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults))
        try assertConfirmedMissing(fixture.root)
    }

    func testPurgeAllIsIdempotentOverMissingRoots() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(
            "does-not-exist-\(UUID().uuidString)")
        let result = BackupLocalDataPurge.purgeAllLocalAccountData(roots: [missing])
        XCTAssertTrue(result.succeeded, "missing roots are ignored, not errors")
        XCTAssertTrue(result.removedRoots.isEmpty)
    }

    func testTransientShareExportPurgeDeletesOnlyCanonicalChildWithoutFollowingSymlinks() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("transient-purge-\(UUID().uuidString)", isDirectory: true)
        let exports = parent.appendingPathComponent("ShareExports", isDirectory: true)
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("transient-purge-outside-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: parent)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideFile = outside.appendingPathComponent("must-survive.txt")
        try Data("private".utf8).write(to: outsideFile)
        try Data("export".utf8).write(to: exports.appendingPathComponent("stale.jpg"))
        try FileManager.default.createSymbolicLink(
            at: exports.appendingPathComponent("outside-link"),
            withDestinationURL: outside
        )

        let result = TransientPlaintextPurge.purgeShareExports(temporaryDirectory: parent)

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.directory, exports.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exports.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
    }

    /// The sealed copies of the On This Day widget are a root of the local-data purge, so sign-out and a deletion of
    /// the local data remove them. A process that wrote no folder adds no root.
    func testTheLocalDataPurgeRemovesTheOnThisDayWidgetFolder() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-purge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent(OnThisDayWidgetLocation.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("sealed".utf8).write(to: folder.appendingPathComponent("manifest.sealed"))

        let roots = BackupLocalDataPurge.localDataRoots(widgetFolder: folder)
        XCTAssertTrue(roots.contains(folder))
        XCTAssertEqual(BackupLocalDataPurge.localDataRoots(widgetFolder: nil).count, roots.count - 1)
        XCTAssertTrue(BackupLocalDataPurge.purgeAllLocalAccountData(roots: roots.filter { $0 == folder }).succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    /// The purge reaches into the group container only while the app may have written a folder there: the owner mark
    /// is set before the first file and removed after a delete that left none. Without the mark the container is not
    /// even looked up.
    func testTheWidgetFolderIsAPurgeRootOnlyWhileItsOwnerMarkIsSet() throws {
        let suite = "widget-written-folder-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        var lookups = 0
        let lookUp = { () -> URL? in
            lookups += 1
            return folder
        }
        XCTAssertNil(OnThisDayWidgetLocation.writtenFolder(defaults: defaults, folder: lookUp), "nothing written")
        XCTAssertEqual(lookups, 0, "without the mark the container is not looked up")
        defaults.set("owner", forKey: OnThisDayWidgetLocation.ownerDefaultsKey)
        XCTAssertEqual(OnThisDayWidgetLocation.writtenFolder(defaults: defaults, folder: lookUp), folder)
        XCTAssertEqual(lookups, 1)
        defaults.removeObject(forKey: OnThisDayWidgetLocation.ownerDefaultsKey)
        XCTAssertNil(OnThisDayWidgetLocation.writtenFolder(defaults: defaults, folder: lookUp))
    }

    /// The sign-out request, the reset from the iOS Settings and the purge that a crash left armed all keep the owner
    /// mark through the wipe of the preferences, so the purge finds the widget folder and deletes it.
    func testEverySignOutPurgeKeepsTheWidgetOwnerMarkAndDeletesTheFolder() throws {
        for path in ["sign-out", "settings reset", "after a crash"] {
            let suite = "widget-purge-mark-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("sealed".utf8).write(to: folder.appendingPathComponent("manifest.sealed"))
            defaults.set("owner", forKey: OnThisDayWidgetLocation.ownerDefaultsKey)
            defaults.set(true, forKey: AppSettingsKey.widgetsEnabled)

            if path == "settings reset" {
                defaults.set(true, forKey: BackupLocalDataPurge.resetOnNextLaunchKey)
                XCTAssertTrue(
                    BackupLocalDataPurge.prepareRequestedResetForLaunch(
                        defaults: defaults, persistentDomainName: suite))
            } else {
                BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults, persistentDomainName: suite)
            }
            XCTAssertNil(defaults.object(forKey: AppSettingsKey.widgetsEnabled), "\(path): the preferences are wiped")
            XCTAssertEqual(defaults.string(forKey: OnThisDayWidgetLocation.ownerDefaultsKey), "owner", path)
            XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults), path)
            if path == "after a crash" {
                // The process claims the purge and ends before it performs it: the folder, the mark and the pending
                // purge stay, and the next launch claims the purge again below.
                _ = try XCTUnwrap(
                    BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: nil, widgetFolder: { folder }),
                    path)
                XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), path)
                XCTAssertTrue(BackupLocalDataPurge.isPurgePending(defaults: defaults), path)
                XCTAssertEqual(defaults.string(forKey: OnThisDayWidgetLocation.ownerDefaultsKey), "owner", path)
            }
            // The claim finds the folder through the mark in the same preferences (compared only, never deleted here).
            let claimed = try XCTUnwrap(
                BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: nil, widgetFolder: { folder }), path)
            XCTAssertTrue(claimed.roots.contains(folder), "\(path): the claimed roots hold the widget folder")

            let written = try XCTUnwrap(
                OnThisDayWidgetLocation.writtenFolder(defaults: defaults, folder: { folder }), path)
            // Only the widget root: the other roots are this machine's real folders.
            let roots = BackupLocalDataPurge.localDataRoots(widgetFolder: written).filter { $0 == folder }
            XCTAssertEqual(roots, [folder], path)
            XCTAssertTrue(BackupLocalDataPurge.purgeIfSignOutRequested(defaults: defaults, roots: roots), path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), path)
            XCTAssertFalse(BackupLocalDataPurge.isPurgePending(defaults: defaults), path)
        }
    }

    #if DEBUG
        /// A first write that sets the owner mark while the sign-out wipes the preferences keeps its mark: the mark waits
        /// for the wipe, so the purge and the next delete still find the folder.
        func testAMarkSetDuringTheSignOutWipeIsKept() throws {
            let suite = "widget-mark-race-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let marked = DispatchGroup()
            OnThisDayWidgetLocation.afterOwnerMarkReadForTesting = {
                marked.enter()
                Thread.detachNewThread {
                    OnThisDayWidgetLocation.setOwnerMark("owner", defaults: defaults)
                    marked.leave()
                }
                // Gives the other thread time to set the mark here, between the read and the wipe.
                _ = marked.wait(timeout: .now() + 0.3)
            }
            defer { OnThisDayWidgetLocation.afterOwnerMarkReadForTesting = nil }
            BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults, persistentDomainName: suite)
            XCTAssertEqual(marked.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(defaults.string(forKey: OnThisDayWidgetLocation.ownerDefaultsKey), "owner")
        }
    #endif

    func testSignOutRemovesTheRelatedFileStagingFolder() throws {
        let roots = BackupLocalDataPurge.localDataRoots(widgetFolder: nil)
        XCTAssertTrue(roots.contains(BackupLocalDataPurge.relatedFileStagingDirectory()))
        XCTAssertTrue(roots.contains(BackupLocalDataPurge.revertStagingDirectory))
        XCTAssertNotEqual(
            BackupLocalDataPurge.revertStagingDirectory, BackupLocalDataPurge.relatedFileStagingDirectory())
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("related-staging-purge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: parent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("left".utf8).write(to: folder.appendingPathComponent("staged"))
        XCTAssertTrue(BackupLocalDataPurge.purgeAllLocalAccountData(roots: [folder]).succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testSignOutRemovesTheDragOutFolderWithEverySessionInIt() throws {
        let roots = BackupLocalDataPurge.localDataRoots(widgetFolder: nil)
        XCTAssertTrue(roots.contains(DragOutStager.sharedStagingDirectory()))
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("dragout-purge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = DragOutStager.sharedStagingDirectory(temporaryDirectory: parent)
        for _ in 0..<2 {
            let session = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
            try Data("left".utf8).write(to: session.appendingPathComponent("IMG_0001.HEIC"))
        }
        XCTAssertTrue(BackupLocalDataPurge.purgeAllLocalAccountData(roots: [folder]).succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testEmptyingRelatedFileStagingKeepsTheFolderAndNeverFollowsLinks() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("related-staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: parent)
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        let outsideFile = outside.appendingPathComponent("must-survive.txt")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("left-folder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("private".utf8).write(to: outsideFile)
        try Data("left".utf8).write(to: folder.appendingPathComponent("left-folder/staged"))
        try Data("left".utf8).write(to: folder.appendingPathComponent(".hidden-staged"))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("outside-link"), withDestinationURL: outside)

        XCTAssertTrue(BackupLocalDataPurge.emptyRelatedFileStaging(temporaryDirectory: parent))

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try Data(contentsOf: outsideFile), Data("private".utf8))
    }

    func testARemovalOutsideItsBoundaryIsRefused() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("related-staging-boundary-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: parent)
        let outside = parent.appendingPathComponent("outside.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("private".utf8).write(to: outside)

        XCTAssertThrowsError(try TransientPlaintextPurge.removeWithoutFollowingLinks(at: outside, boundary: folder))
        XCTAssertEqual(try Data(contentsOf: outside), Data("private".utf8))
    }

    func testALinkInPlaceOfTheRelatedFileStagingFolderIsRemovedWithoutFollowing() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("related-staging-link-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: parent)
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        let outsideFile = outside.appendingPathComponent("must-survive.txt")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("private".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)

        XCTAssertTrue(BackupLocalDataPurge.emptyRelatedFileStaging(temporaryDirectory: parent))

        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path))
        XCTAssertEqual(try Data(contentsOf: outsideFile), Data("private".utf8))
    }

    func testAMissingRelatedFileStagingFolderIsEmptyAndStaysAbsent() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("related-staging-missing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        XCTAssertTrue(BackupLocalDataPurge.emptyRelatedFileStaging(temporaryDirectory: parent))

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: parent).path))
    }

    func testAnEntryThatCannotBeRemovedLeavesRelatedFileStagingUnclean() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("related-staging-locked-\(UUID().uuidString)", isDirectory: true)
        let locked = BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: parent)
            .appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: parent)
        }
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("left".utf8).write(to: locked.appendingPathComponent("staged"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)

        XCTAssertFalse(BackupLocalDataPurge.emptyRelatedFileStaging(temporaryDirectory: parent))
        XCTAssertTrue(FileManager.default.fileExists(atPath: locked.appendingPathComponent("staged").path))
    }

    func testDisplayWakePolicyRequiresExplicitForegroundActiveBackup() {
        for optedIn in [false, true] {
            for foreground in [false, true] {
                for active in [false, true] {
                    XCTAssertEqual(
                        BackupDisplayWakePolicy.shouldKeepDisplayAwake(
                            userOptedIn: optedIn,
                            applicationIsForegroundActive: foreground,
                            backupIsActivelyProcessing: active
                        ),
                        optedIn && foreground && active
                    )
                }
            }
        }
        XCTAssertFalse(AppSettingsDefault.keepDisplayAwakeDuringForegroundBackup)
    }

    @MainActor
    func testSignOutBarrierRejectsOverlapAndWaitsForCleanup() async {
        let barrier = AccountSignOutBarrier()
        let gate = Gate()
        var completed = 0

        XCTAssertTrue(
            barrier.begin {
                await gate.wait()
                completed += 1
            })
        XCTAssertTrue(barrier.isRunning)
        XCTAssertFalse(barrier.begin { completed += 100 })

        await gate.open()
        await barrier.waitUntilFinished()

        XCTAssertFalse(barrier.isRunning)
        XCTAssertEqual(completed, 1)
    }
}

extension BackupLocalDataPurge {
    /// Claims and runs an armed sign-out purge in one step; whether it ran and succeeded.
    static func purgeIfSignOutRequested(defaults: UserDefaults, roots: [URL]) -> Bool {
        claimSignOutPurge(defaults: defaults, roots: roots)?.perform(defaults: defaults).succeeded == true
    }
}
