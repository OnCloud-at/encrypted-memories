import AVFoundation
import AlbumCore
import AlbumSyncCore
import Foundation
import MLSearchCore
import MediaByteCache
import MediaCacheUIKitAdapter
import MediaFeedCore
import MediaLocationCore
import PhotoLibraryBackupAdapter
import PhotosCore
import ProtonAuth
import ProtonDriveBackend
import TimelineCore
import UIKit
import UploadCore
import os

#if DEBUG
    /// A deterministic, offline account for hosted tests and UI tests. Debug builds only.
    ///
    /// It replaces only the account backend and its content inside the process-wide `MobileAccountRuntime`. Every
    /// production layer above it (scene roots, tab shell, timeline screens, grids, selection, search, viewer) renders
    /// unchanged. No real account, keychain entry, network request, or physical device is involved.
    @MainActor final class MobileSignedInFixture {
        nonisolated static let sectionNames = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta"]
        nonisolated static let videoNodeID = "zeta-video"
        /// With this launch argument every fixture video streams a short grey clip, so a UI test can play it.
        nonisolated static let playableVideoArgument = "-EncryptedMemoriesPlayableVideoFixture"
        /// Together with `playableVideoArgument`: the clip lasts 8 seconds, so a UI test sees a video play and end.
        nonisolated static let shortPlayableVideoArgument = "-EncryptedMemoriesShortPlayableVideoFixture"
        /// With this launch argument the library also holds photos of today's month and day in earlier years.
        nonisolated static let onThisDayArgument = "-EncryptedMemoriesOnThisDayFixture"
        /// The On This Day memories: three photos and one video one year ago, one photo three years ago.
        nonisolated static let onThisDayMemories: [(nodeID: String, yearsAgo: Int, hour: Int, isVideo: Bool)] = [
            ("memory-1y-0", 1, 9, false), ("memory-1y-1", 1, 10, false), ("memory-1y-2", 1, 11, false),
            ("memory-1y-video", 1, 12, true), ("memory-3y-0", 3, 12, false),
        ]
        /// Together with `onThisDayArgument`: one photo more in each of four other years, so the year row scrolls on
        /// every iPhone and a later year peeks in at its edge.
        nonisolated static let onThisDayManyYearsArgument = "-EncryptedMemoriesOnThisDayManyYearsFixture"
        nonisolated static let onThisDayMoreYears: [(nodeID: String, yearsAgo: Int, hour: Int, isVideo: Bool)] = [
            ("memory-2y-0", 2, 12, false), ("memory-4y-0", 4, 12, false), ("memory-5y-0", 5, 12, false),
            ("memory-7y-0", 7, 12, false),
        ]
        /// The one original that every fixture photo offers as the original of its edit.
        nonisolated static let editedOriginalUID = PhotoUID(volumeID: "fixture", nodeID: "edited-original")

        nonisolated static let accountUID = "fixture-account"

        let session = ProtonSession(
            uid: accountUID, accessToken: "fixture-access", refreshToken: "fixture-refresh",
            keyPassword: "fixture-key")
        let sections: [TimelineSection]
        let backend: MobileFixtureBackend
        /// The owned albums; the backend serves an album's route from their members.
        let albums = MobileFixtureAlbums(
            startsEmpty: ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesEmptyAlbumFixture"),
            hasManyAlbums: ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesManyAlbumsFixture"),
            failsFirstAdd: ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesAlbumAddPartialFailure"))
        let cache: ThumbnailCache
        let feed: UIKitThumbnailFeed
        var items: [PhotoItem] { sections.flatMap(\.items) }

        private let runtime: MobileAccountRuntime
        private let cacheDirectory: URL
        private var backupFixture: PhotoLibraryBackupController?
        private var albumSyncFixture: AlbumSyncController?
        /// Holds the offline scenario's network for the life of the fixture.
        private var offlineNetwork: MobileFixtureOfflineNetwork?

        /// `includesVideo` adds one video as the newest item; the UI tests use it, the hosted tests count photos only.
        init(
            runtime: MobileAccountRuntime = .shared, itemsPerSection: Int = 36, includesVideo: Bool = false,
            cacheRuntimeState: LibraryRuntimeState = .shared
        ) async throws {
            guard !BackupLocalDataPurge.isPurgePending() else { throw MobileFixtureError.pendingAccountPurge }
            self.runtime = runtime
            cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "signed-in-fixture-" + UUID().uuidString)
            var sections: [TimelineSection] = []
            var thumbnails: [PhotoUID: Data] = [:]
            let calendar = Calendar(identifier: .gregorian)
            for (sectionIndex, name) in Self.sectionNames.enumerated() {
                let sectionDate = calendar.date(from: DateComponents(year: 2026, month: sectionIndex + 1, day: 12))!
                var items: [PhotoItem] = []
                for index in 0..<itemsPerSection {
                    let uid = PhotoUID(volumeID: "fixture", nodeID: "\(name)-\(index)")
                    let bitmap = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 160)).image { context in
                        UIColor(
                            hue: CGFloat(sectionIndex) / CGFloat(Self.sectionNames.count), saturation: 0.55,
                            brightness: 0.45 + 0.5 * CGFloat(index % 6) / 6, alpha: 1
                        ).setFill()
                        context.fill(CGRect(x: 0, y: 0, width: 160, height: 160))
                        if ProcessInfo.processInfo.arguments.contains(FixturePortrait.argument) {
                            FixturePortrait.draw(index % FixturePortrait.count, in: context)
                        }
                        // Photos of one color have no picture to compare.
                        if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDuplicatesPossibleDetails") {
                            UIColor.black.setFill()
                            context.fill(CGRect(x: 20, y: 40, width: 60, height: 90))
                        }
                    }
                    guard let data = bitmap.jpegData(compressionQuality: 0.8) else { throw MobileFixtureError.bitmap }
                    thumbnails[uid] = data
                    items.append(
                        PhotoItem(
                            uid: uid, captureTime: sectionDate.addingTimeInterval(TimeInterval(index) * 60),
                            mediaType: "image/jpeg"))
                }
                if includesVideo, sectionIndex == Self.sectionNames.count - 1 {
                    // The newest item is one video whose stream is unavailable, like a video that an offline
                    // account cannot play.
                    let uid = PhotoUID(volumeID: "fixture", nodeID: Self.videoNodeID)
                    thumbnails[uid] = thumbnails[items[0].uid]
                    items.append(
                        PhotoItem(
                            uid: uid, captureTime: sectionDate.addingTimeInterval(TimeInterval(itemsPerSection) * 60),
                            mediaType: "video/quicktime", durationSeconds: 3))
                }
                sections.append(
                    TimelineSection(id: "fixture-\(name)", date: sectionDate, title: "Fixture \(name)", items: items))
            }
            if ProcessInfo.processInfo.arguments.contains(Self.onThisDayArgument) {
                let memories = try Self.makeOnThisDayMemories(
                    now: MobileUITestLaunch.fixtureToday ?? Date(), calendar: .current)
                thumbnails.merge(memories.thumbnails) { first, _ in first }
                sections.insert(memories.section, at: 0)
            }
            let original = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 160)).image { context in
                UIColor.gray.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 160, height: 160))
            }
            thumbnails[Self.editedOriginalUID] = original.jpegData(compressionQuality: 0.8)
            self.sections = sections
            backend = MobileFixtureBackend(
                sections: sections, thumbnails: thumbnails, albumMembers: { [albums] in albums.members(of: $0) })
            cache = ThumbnailCache(rootDirectory: cacheDirectory, runtimeState: cacheRuntimeState)
            feed = UIKitThumbnailFeed(cache: cache, loader: backend)
            for (uid, data) in thumbnails {
                await cache.store(data, for: uid)
            }
            _ = await feed.warmDecoded(thumbnails.keys.map { $0 })
        }

        /// Photos and one video of `now`'s calendar day in earlier years, in their own section, oldest first.
        static func makeOnThisDayMemories(
            now: Date, calendar: Calendar
        ) throws -> (section: TimelineSection, thumbnails: [PhotoUID: Data]) {
            let today = calendar.startOfDay(for: now)
            var thumbnails: [PhotoUID: Data] = [:]
            var items: [PhotoItem] = []
            let manyYears = ProcessInfo.processInfo.arguments.contains(onThisDayManyYearsArgument)
            for (index, memory) in (onThisDayMemories + (manyYears ? onThisDayMoreYears : [])).enumerated() {
                guard let day = calendar.date(byAdding: .year, value: -memory.yearsAgo, to: today),
                    let time = calendar.date(byAdding: .hour, value: memory.hour, to: day)
                else { throw MobileFixtureError.bitmap }
                let uid = PhotoUID(volumeID: "fixture", nodeID: memory.nodeID)
                let bitmap = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 160)).image { context in
                    UIColor(hue: 0.08 * CGFloat(index), saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 160, height: 160))
                }
                guard let data = bitmap.jpegData(compressionQuality: 0.8) else { throw MobileFixtureError.bitmap }
                thumbnails[uid] = data
                items.append(
                    PhotoItem(
                        uid: uid, captureTime: time, mediaType: memory.isVideo ? "video/quicktime" : "image/jpeg",
                        durationSeconds: memory.isVideo ? 3 : nil))
            }
            items.sort { $0.captureTime < $1.captureTime }
            let section = TimelineSection(
                id: "fixture-memories", date: items[0].captureTime, title: "Fixture memories", items: items)
            return (section, thumbnails)
        }

        /// Signs the shared account runtime in with this fixture. Library content first, then the session, so the
        /// runtime's session observer finds an already configured account and does not start a network backend.
        func install() {
            runtime.libraryModel.installIsolatedLibrary(
                session: session, store: runtime.sessionModel.sessionStore, backend: backend,
                sections: MobileUITestLaunch.libraryLoadScenario == nil ? sections : [],
                thumbnailFeed: feed,
                albums: AlbumsRepository(
                    catalogBackend: albums, writeBackend: albums, capabilities: MobileFixtureAlbums.capabilities))
            runtime.libraryModel.settleIsolatedLibraryForTesting()
            if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesMapFixture"),
                let photos = sections.first?.items.prefix(2)
            {
                runtime.libraryModel.locationIndex.replaceAll(
                    photos.map {
                        PhotoCoordinate(uid: $0.uid, latitude: 20, longitude: 30, date: $0.captureTime)
                    })
            }
            if let scenario = MobileUITestLaunch.libraryLoadScenario {
                installLibraryLoadScenario(scenario)
            } else if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesOfflineVideo") {
                offlineNetwork = MobileFixtureOfflineNetwork()
            }
            if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDeletedBackupFixture") {
                installDeletedBackupFixture()
            } else if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesFailedBackupFixture") {
                installDeletedBackupFixture(failedItems: true)
            } else if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesPausedBackupFixture") {
                installPausedBackupFixture()
            } else if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesRunningBackupFixture") {
                installRunningBackupFixture()
            } else if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesIntroductionFirstSignIn") {
                _ = installBackupFixture(named: "introduction-backup", install: { _ in true })
            }
            let drawsPeople = ProcessInfo.processInfo.arguments.contains(FixturePortrait.argument)
            if drawsPeople || ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesSmartCollectionsFixture") {
                runtime.libraryModel.installIsolatedSmartSearchForTesting(
                    MobileFixtureSmartSearch.makeController(
                        directory: cacheDirectory, pets: Array(items.prefix(3)),
                        portraits: drawsPeople ? Array(items.prefix(36)).map(\.uid) : []))
            }
            if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesAlbumSyncReasonsFixture") {
                installAlbumSyncReasonsFixture()
            }
            if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDuplicatesFixture") {
                let items = sections.prefix(2).flatMap { $0.items.prefix(2) }
                let groups = sections.prefix(2).map { $0.items.prefix(2).map(\.uid) }
                // The second copy of the last group, or of every group, has other details, so those groups list as
                // differing copies.
                let differing =
                    ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDuplicatesOnlyDifferingDetails")
                    ? groups
                    : ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDuplicatesDifferingDetails")
                        ? Array(groups.suffix(1)) : []
                runtime.libraryModel.installIsolatedDuplicatesForTesting(
                    MobileFixtureDuplicates(
                        groups: groups,
                        captureDates: Dictionary(
                            items.map { ($0.uid, $0.captureTime) }, uniquingKeysWith: { first, _ in first }),
                        rescanDropsLastGroup: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesRescanDropsGroup"),
                        scanDelay: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesSlowScan") ? .seconds(5) : nil,
                        invalidatingMergeReloadFails: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesReloadFailure"),
                        mergeFailure: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesPermanentMergeFailure")
                            ? .userAuthenticationRequired
                            : ProcessInfo.processInfo.arguments.contains(
                                "-EncryptedMemoriesDuplicatesMergeFailure") ? .notConnectedToInternet : nil,
                        refusesKeep: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesKeepRefused"),
                        fingerprints: Dictionary(
                            uniqueKeysWithValues: differing.map { ($0[1], ExactDuplicateFingerprint(pixelWidth: 1)) }),
                        possible: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesPossibleDetails")
                            ? MobileFixtureDuplicates.possibleFixture(
                                sections.dropFirst(2).first.map { Array($0.items.prefix(2)) } ?? [])
                            : nil))
            } else if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDuplicatesWideFixture") {
                // One group with more copies than fit on the screen, and one whose two copies fit.
                let wide = Array(sections[0].items.prefix(12))
                let fitting = Array(sections[1].items.prefix(2))
                runtime.libraryModel.installIsolatedDuplicatesForTesting(
                    MobileFixtureDuplicates(
                        groups: [wide.map(\.uid), fitting.map(\.uid)],
                        captureDates: Dictionary(
                            (wide + fitting).map { ($0.uid, $0.captureTime) }, uniquingKeysWith: { first, _ in first }))
                )
            } else if MobileUITestLaunch.usesLargeDuplicatesFixture {
                // Each of the 3,500 photos belongs to exactly one content hash.
                let items = sections.flatMap(\.items)
                var start = 0
                let groups = (0..<1_500).map { index in
                    let end = start + (index.isMultiple(of: 3) ? 3 : 2)
                    defer { start = end }
                    return items[start..<end].map(\.uid)
                }
                // A held scan or check keeps its screen for 300 s, longer than any test (the longest takes about
                // 31 s). No test waits for the end of the hold, so a slow runner cannot lose the screen.
                let hold = Duration.seconds(300)
                runtime.libraryModel.installIsolatedDuplicatesForTesting(
                    MobileFixtureDuplicates(
                        groups: groups,
                        captureDates: Dictionary(
                            items.map { ($0.uid, $0.captureTime) }, uniquingKeysWith: { first, _ in first }),
                        scanDelay: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesSlowScan") ? hold : nil,
                        rankDelay: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesSlowCheck") ? hold : nil,
                        // Each batch of Merge All takes a while, so a UI test can stop it.
                        mergeDelay: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesSlowMerge") ? .milliseconds(500) : nil))
            } else if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesDuplicatesCheckingFixture") {
                runtime.libraryModel.installIsolatedDuplicatesForTesting(
                    MobileFixtureDuplicates(
                        groups: [], checking: true,
                        buildInterruptions: ProcessInfo.processInfo.arguments.contains(
                            "-EncryptedMemoriesDuplicatesInterruptedCheck") ? 2 : 0))
            }
            runtime.sessionModel.installIsolatedSession(session)
        }

        private func installLibraryLoadScenario(_ scenario: String) {
            let model = runtime.libraryModel
            switch scenario {
            case "pending", "later", "offline":
                model.applyIsolatedLibraryLoadEventsForTesting([])
                if scenario == "offline" {
                    offlineNetwork = MobileFixtureOfflineNetwork()
                } else if scenario == "later" {
                    model.installIsolatedInitialLoadForTesting { [self] in
                        do { try await Task.sleep(for: .seconds(20)) } catch { return }
                        model.installIsolatedLibrary(
                            session: session, store: runtime.sessionModel.sessionStore,
                            backend: backend, sections: sections, thumbnailFeed: feed
                        )
                        model.settleIsolatedLibraryForTesting()
                    }
                }
            case "failed", "cached-empty-failed":
                let events: [LibraryLoadEvent] =
                    scenario == "cached-empty-failed"
                    ? [
                        .inventoryResolved(count: 0, cached: true),
                        .failed(message: "Fixture first load failed", retryable: true),
                    ]
                    : [.failed(message: "Fixture first load failed", retryable: true)]
                model.applyIsolatedLibraryLoadEventsForTesting(events)
            case "open-rejected":
                // Proton rejected the session: the sentence stays and Try again goes.
                model.applyIsolatedOpenFailureForTesting(
                    ProtonAuthError.apiError(code: 401, message: "Fixture rejected session"), session: session)
            case "open-lost-scope":
                // The drive scope is lost for good: the screen shows its title alone, with no Try again.
                model.applyIsolatedOpenFailureForTesting(MobileFixtureLostScopeError(), session: session)
            case "empty", "backup-on":
                installEmptyBackupFixture(enabled: scenario == "backup-on")
            case "unavailable":
                break
            default:
                assertionFailure("Unknown library load fixture")
            }
        }

        private func installEmptyBackupFixture(enabled: Bool) {
            let directory = cacheDirectory.appendingPathComponent("empty-backup", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let suite = "empty-backup-fixture"
                guard let defaults = UserDefaults(suiteName: suite),
                    let journal = EditReplacementJournalFileStore.shared(accountDataDirectory: directory)
                else { throw MobileFixtureError.bitmap }
                defaults.removePersistentDomain(forName: suite)
                let controller = PhotoLibraryBackupController(
                    configuration: .init(
                        accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                    identityResolver: MobileFixtureBackupBackend(), uploader: MobileFixtureBackupBackend(),
                    replacementJournal: journal
                )
                if enabled {
                    guard controller.installFailedItemsFixtureForTesting(kinds: []) else {
                        throw MobileFixtureError.bitmap
                    }
                }
                backupFixture = controller
                runtime.libraryModel.installIsolatedBackupForTesting(controller)
            } catch {
                assertionFailure("The empty backup fixture could not be installed")
            }
        }

        static let albumSyncFixtureAlbumID = "fixture-album-sync"

        /// One synced album whose last run left two photos outside the Proton album.
        private func installAlbumSyncReasonsFixture() {
            let directory = cacheDirectory.appendingPathComponent("albumsync", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var configuration = AlbumSyncController.Configuration(
                    accountDataDirectory: directory, databasePolicy: .conservative)
                configuration.exclusions = PendingGridSession.openStore(
                    accountDataDirectory: directory, policy: .conservative)
                let controller = AlbumSyncController(
                    configuration: configuration,
                    identityResolver: MobileFixtureBackupBackend(), uploader: MobileFixtureBackupBackend(),
                    remoteOps: MobileFixtureAlbumSyncRemoteOps())
                guard
                    controller.installNotInAlbumFixtureForTesting(
                        albumID: Self.albumSyncFixtureAlbumID, title: "Fixture Album Sync")
                else { return }
                albumSyncFixture = controller
                runtime.libraryModel.installIsolatedAlbumSyncForTesting(controller)
            } catch {
                assertionFailure("The album sync fixture could not be installed")
            }
        }

        /// A visible local preview without reading the person's Photos library in UI tests.
        static func backupProblemThumbnail(for uid: PhotoUID) -> CGImage? {
            guard !ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesMissingProblemPreview"),
                uid.localPendingNamespace == .photoLibrary, uid.nodeID.hasPrefix("fixture-")
            else { return nil }
            return UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120)).image { context in
                UIColor.magenta.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
            }.cgImage
        }

        private func installDeletedBackupFixture(failedItems: Bool = false) {
            let directory = cacheDirectory.appendingPathComponent("backup", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard let journal = EditReplacementJournalFileStore.shared(accountDataDirectory: directory),
                    let defaults = UserDefaults(suiteName: "deleted-backup-fixture")
                else { return }
                defaults.removePersistentDomain(forName: "deleted-backup-fixture")
                var configuration = PhotoLibraryBackupController.Configuration(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults)
                configuration.useProblemListFixture()
                let controller = PhotoLibraryBackupController(
                    configuration: configuration,
                    identityResolver: MobileFixtureBackupBackend(), uploader: MobileFixtureBackupBackend(),
                    replacementJournal: journal)
                let installed: Bool
                if failedItems {
                    let arguments = ProcessInfo.processInfo.arguments
                    let kinds: [BackupIssueKind]
                    var failedKinds: [BackupIssueKind] = []
                    if arguments.contains("-EncryptedMemoriesNetworkOnlyBackupFixture") {
                        kinds = [.network]
                    } else if arguments.contains("-EncryptedMemoriesAccountStorageOnlyBackupFixture") {
                        kinds = [.accountStorage]
                    } else if arguments.contains("-EncryptedMemoriesNoUserResolvableBackupFixture") {
                        kinds = [.network, .deletedElsewhere, .remoteService]
                    } else if arguments.contains("-EncryptedMemoriesStoppedRefusalBackupFixture") {
                        kinds = [.remoteService, .permission]
                        failedKinds = [.remoteService]
                    } else if arguments.contains("-EncryptedMemoriesCalmOnlyBackupFixture") {
                        kinds = [.remoteService]
                    } else {
                        kinds = [.network, .accountStorage, .deletedElsewhere, .remoteService]
                    }
                    installed = controller.installFailedItemsFixtureForTesting(kinds: kinds, failedKinds: failedKinds)
                } else {
                    let large = ProcessInfo.processInfo.arguments.contains(
                        "-EncryptedMemoriesDeletedBackupLargeFixture")
                    let ended = ProcessInfo.processInfo.arguments.contains(
                        "-EncryptedMemoriesEndedDeletedBackupFixture")
                    installed = controller.installDeletedElsewhereFixtureForTesting(
                        count: large
                            ? 5_000
                            : ProcessInfo.processInfo.arguments.contains(
                                "-EncryptedMemoriesDeletedBackupPair") ? 2 : 1, ended: ended)
                }
                guard installed else { return }
                backupFixture = controller
                runtime.libraryModel.installIsolatedBackupForTesting(controller)
            } catch {
                assertionFailure("The deleted backup fixture could not be installed")
            }
        }

        /// One Apple Photos photo that waits for its upload in the grid while the person paused the backup.
        private func installPausedBackupFixture() {
            guard installBackupFixture(named: "paused-backup", install: { $0.installPausedBackupFixtureForTesting() })
            else { return }
            if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesExcludedBackupFixture") {
                excludeWaitingPhoto()
            }
        }

        /// A first backup with queued photos and an active pass.
        private func installRunningBackupFixture() {
            _ = installBackupFixture(
                named: "running-backup", install: { $0.installRunningBackupFixtureForTesting() })
        }

        /// A backup controller on its own fixture stores, installed into the library model when `install` prepared it.
        private func installBackupFixture(
            named name: String, install: (PhotoLibraryBackupController) -> Bool
        ) -> Bool {
            let directory = cacheDirectory.appendingPathComponent(name, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard let defaults = UserDefaults(suiteName: "\(name)-fixture"),
                    let store = PendingGridSession.openStore(accountDataDirectory: directory, policy: .conservative)
                else { return false }
                defaults.removePersistentDomain(forName: "\(name)-fixture")
                let controller = PhotoLibraryBackupController(
                    configuration: .init(
                        accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                    identityResolver: MobileFixtureBackupBackend(), uploader: MobileFixtureBackupBackend(),
                    pendingStore: store, requiresPendingStore: true)
                guard install(controller) else { return false }
                backupFixture = controller
                runtime.libraryModel.installIsolatedPendingBackupForTesting(
                    controller, store: store, remote: MobileFixturePendingRemoteEffects())
                return true
            } catch {
                assertionFailure("The \(name) fixture could not be installed")
                return false
            }
        }

        /// The person deleted the waiting photo and removed it from Recently Deleted: the Backup settings list it as
        /// excluded from the backup.
        private func excludeWaitingPhoto() {
            let uid = PhotoUID(localPending: .photoLibrary, identifier: "fixture-paused-photo")
            let model = runtime.libraryModel
            Task { @MainActor in
                // The pending grid starts its coordinator on its own; a delete before it shows the photo does nothing.
                @MainActor func shows() -> Bool {
                    model.pendingGrid?.pendingSnapshot.tiles.contains { $0.item.uid == uid } == true
                }
                for _ in 0..<200 where !shows() { try? await Task.sleep(for: .milliseconds(50)) }
                guard await model.pendingGrid?.delete([uid]) == true else { return }
                _ = await model.pendingGrid?.removeFromTrashList([uid])
            }
        }

        /// Installs only the library content into an isolated model (no session, no shared runtime): for probes that
        /// host one production screen in a test window.
        func install(into model: MobileLibraryModel) {
            model.installIsolatedLibrary(
                session: session, store: runtime.sessionModel.sessionStore, backend: backend, sections: sections,
                thumbnailFeed: feed, thumbnailCache: cache)
        }

        func install(
            into model: MobileLibraryModel,
            backend: any PhotosBackend,
            sections: [TimelineSection],
            thumbnailFeed: UIKitThumbnailFeed,
            thumbnailCache: ThumbnailCache,
            previewCache: ThumbnailCache? = nil
        ) {
            model.installIsolatedLibrary(
                session: session, store: runtime.sessionModel.sessionStore, backend: backend, sections: sections,
                thumbnailFeed: thumbnailFeed, thumbnailCache: thumbnailCache, previewCache: previewCache)
        }

        /// Clears fixture state through the session observer without requesting another persistent-data purge.
        func clearSession() {
            runtime.sessionModel.installIsolatedSession(nil)
        }

        func removeCache() {
            try? FileManager.default.removeItem(at: cacheDirectory)
        }
    }

    private struct MobileFixtureBackupBackend: PhotoUploading, UploadIdentityResolving {
        let capabilities = UploadBackendCapabilities(
            canUpload: true, supportsCancel: true,
            supportsPauseResume: false, supportsResumeAcrossRelaunch: false)

        func upload(
            _ request: PhotoUploadRequest, onProgress: @Sendable @escaping (UploadProgress) -> Void
        ) async throws -> PhotoUID { throw MobileFixtureError.unavailable }
        func reserveNetwork(allowsExpensiveNetwork: Bool) async throws -> UploadNetworkReservation {
            try await UploadNetworkAdmission().reserve(allowsExpensiveNetwork: allowsExpensiveNetwork)
        }
        func cancel(token: UUID) async {}
        func resolve(_ descriptor: UploadResourceDescriptor) async throws -> UploadPreflightResult {
            throw MobileFixtureError.unavailable
        }
        func recordUploaded(
            _ descriptor: UploadResourceDescriptor, identity: UploadIdentity,
            remoteVolumeID: String, remoteLinkID: String
        ) async throws { throw MobileFixtureError.unavailable }
    }

    /// Proton effects of pending photos on an offline account: every call waits for a retry.
    private struct MobileFixturePendingRemoteEffects: PendingRemoteEffects {
        func restore(_ uids: [PhotoUID]) async -> PendingBatchEffectResult { .init(retry: Set(uids)) }
        func setFavorite(_ uid: PhotoUID, favorite: Bool) async -> PendingEffectResult { .retry }
        func addToAlbum(_ uid: PhotoUID, albumID: String) async -> PendingEffectResult { .retry }
    }

    /// Remote album operations of an offline account: every call fails.
    private struct MobileFixtureAlbumSyncRemoteOps: AlbumSyncRemoteAlbumOps {
        func listAlbums() async throws -> [AlbumSyncRemoteAlbum] { throw MobileFixtureError.unavailable }
        func createAlbum(name: String) async throws -> String { throw MobileFixtureError.unavailable }
        func childMainLinkIDs(albumID: String) async throws -> Set<String> { throw MobileFixtureError.unavailable }
        func attach(_ photos: [AlbumSyncAttachCandidate], albumID: String) async throws -> AlbumSyncAttachResult {
            throw MobileFixtureError.unavailable
        }
    }

    /// A lost drive scope on the account open: no sentence and no Try again.
    struct MobileFixtureLostScopeError: LibraryChangeTerminalError {}

    /// Groups of exact copies in memory. A merge keeps the chosen photo and moves the other copies to Trash.
    /// `checking` leaves the library check running: its index is not built, and its build stays at 1,234 of 15,000.
    /// The first copy of each group is a favorite in an own album, so the screen shows badges and a reason.
    final class MobileFixtureDuplicates: ExactDuplicateMerging, @unchecked Sendable {
        func excludingMerges(_ body: () async throws -> Void) async throws { try await body() }
        private let lock = NSLock()
        private var groups: [ExactDuplicateGroup]
        private let checking: Bool
        private let dates: [PhotoUID: Date]
        /// A scan after the first load of the screen leaves out the last group, so a UI test sees whether the
        /// screen scanned again. The Collections entry does not scan unchecked candidates.
        private let rescanDropsLastGroup: Bool
        /// Holds the metadata check so the UI test can inspect its progress-only state.
        private let rankDelay: Duration?
        private let scanDelay: Duration?
        /// The time that each merge batch takes. Nil merges at once.
        private let mergeDelay: Duration?
        /// False stands for a merge whose check cannot run yet, which keeps Recently Deleted from being emptied.
        private let confirmsNoPendingMerges: Bool
        /// Called at each check for a pending merge, before the answer.
        private let onConfirmNoPendingMerges: (@Sendable () -> Void)?
        /// Called at the start of each merge batch. A test holds the batch here.
        private let beforeMerge: (@Sendable () async -> Void)?
        private var scans = 0
        private let invalidatingMergeReloadFails: Bool
        private var reloadMustFail = false
        private let buildInterruptions: Int
        private var buildCalls = 0
        private var indexComplete = false
        /// One failed group on the first merge, so the real alert can retry it.
        private var mergeFailure: URLError.Code?
        /// A keep suggestion of the review list stays as the server leaves it: one copy is shared, so every copy of
        /// its group stays, and the outcome names each of them.
        private let refusesKeep: Bool
        /// The details of copies that differ from the others. Every other copy has a fingerprint without values.
        private let fingerprints: [PhotoUID: ExactDuplicateFingerprint]
        /// The check returns an empty list unless the fixture supplies matches.
        private let possible: PossibleDuplicateScan

        init(
            groups members: [[PhotoUID]], checking: Bool = false, captureDates: [PhotoUID: Date] = [:],
            rescanDropsLastGroup: Bool = false, scanDelay: Duration? = nil, rankDelay: Duration? = nil,
            mergeDelay: Duration? = nil,
            confirmsNoPendingMerges: Bool = true, onConfirmNoPendingMerges: (@Sendable () -> Void)? = nil,
            beforeMerge: (@Sendable () async -> Void)? = nil, invalidatingMergeReloadFails: Bool = false,
            buildInterruptions: Int = 0, mergeFailure: URLError.Code? = nil, refusesKeep: Bool = false,
            fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [:], possible: PossibleDuplicateScan? = nil
        ) {
            groups = members.enumerated().map { index, members in
                ExactDuplicateGroup(contentHash: "fixture-copies-\(index)", hashKeyEpoch: "fixture", members: members)
            }
            self.checking = checking
            dates = captureDates
            self.rescanDropsLastGroup = rescanDropsLastGroup
            self.rankDelay = rankDelay
            self.scanDelay = scanDelay
            self.mergeDelay = mergeDelay
            self.confirmsNoPendingMerges = confirmsNoPendingMerges
            self.onConfirmNoPendingMerges = onConfirmNoPendingMerges
            self.beforeMerge = beforeMerge
            self.invalidatingMergeReloadFails = invalidatingMergeReloadFails
            self.buildInterruptions = buildInterruptions
            self.mergeFailure = mergeFailure
            self.refusesKeep = refusesKeep
            self.fingerprints = fingerprints
            self.possible = possible ?? PossibleDuplicateScan()
        }

        /// Two photos of the same moment and camera as a JPEG and a smaller HEIC: possibly the same photo.
        static func possibleFixture(_ items: [PhotoItem]) -> PossibleDuplicateScan? {
            guard items.count == 2 else { return nil }
            let details = { (type: String) in
                ExactDuplicateFingerprint(
                    captureTime: items[0].captureTime, device: "Fixture Camera", pixelWidth: 4000, pixelHeight: 3000,
                    mimeType: type)
            }
            return PossibleDuplicateScan(
                groups: [PossibleDuplicateGroup(members: items.map(\.uid), differences: [.fileType])],
                byteSizes: [items[0].uid: 3_400_000, items[1].uid: 1_200_000],
                fingerprints: [items[0].uid: details("image/jpeg"), items[1].uid: details("image/heic")])
        }

        func possibleDuplicates(
            excluding known: [[PhotoUID]], policy: PossibleDuplicatePolicy
        ) async -> PossibleDuplicateCheck {
            .checked(policy == .moments ? PossibleDuplicateScan() : possible)
        }

        func pendingMergeCount() -> Int? { confirmsNoPendingMerges ? 0 : 1 }

        func confirmNoPendingMerges() async -> Bool {
            onConfirmNoPendingMerges?()
            return confirmsNoPendingMerges
        }

        func duplicateGroups(
            progress: @escaping @Sendable (ExactDuplicateScanProgress) async -> Void
        ) async throws -> ExactDuplicateScan {
            if let scanDelay { try await Task.sleep(for: scanDelay) }
            let (groups, coverage) = try lock.withLock {
                if reloadMustFail {
                    reloadMustFail = false
                    throw MobileFixtureError.unavailable
                }
                scans += 1
                return (
                    rescanDropsLastGroup && scans > 1 ? Array(groups.dropLast()) : groups,
                    checking && !indexComplete ? ExactDuplicateCoverage.indexing : .complete
                )
            }
            let sizes: [Int64] = [5_200_000, 387_000]
            return ExactDuplicateScan(
                groups: groups, coverage: coverage,
                byteSizes: Dictionary(
                    groups.enumerated().map { ($1.id, sizes[$0 % sizes.count]) },
                    uniquingKeysWith: { first, _ in first }))
        }

        func fallbackMembers(of groups: [ExactDuplicateGroup]) async -> [String: [PhotoUID]] {
            Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.members) })
        }

        func rankMembers(
            of groups: [ExactDuplicateGroup], ranked: @escaping @Sendable (ExactDuplicateRankingPage) async -> Void
        ) async {
            if let rankDelay {
                do { try await Task.sleep(for: rankDelay) } catch { return }
            }
            let facts = groups.map { group in
                let memberFacts = group.members.enumerated().map { index, member in
                    (
                        member,
                        ExactDuplicateKeepFacts(
                            isInOwnAlbum: index == 0, isFavorite: index == 0, isNamedByManifest: false,
                            captureDate: dates[member])
                    )
                }
                return (group.id, Dictionary(memberFacts, uniquingKeysWith: { first, _ in first }))
            }
            // The copies of a group share their metadata unless `fingerprints` gives a copy other details.
            let fingerprints = Dictionary(
                uniqueKeysWithValues: groups.map { group in
                    (
                        group.id,
                        Dictionary(
                            uniqueKeysWithValues: group.members.map {
                                ($0, self.fingerprints[$0] ?? ExactDuplicateFingerprint())
                            })
                    )
                })
            let storedDetails = fingerprints.mapValues { members in
                members.mapValues { fingerprint -> Set<StoredDetail> in
                    guard let width = fingerprint.pixelWidth else { return [] }
                    return [StoredDetail(section: "Media", field: "Width", value: Data("[\(width)]".utf8))]
                }
            }
            await ranked(
                ExactDuplicateRankingPage(
                    members: Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.members) }),
                    groupCount: groups.count, facts: Dictionary(uniqueKeysWithValues: facts),
                    fingerprints: fingerprints, storedDetails: storedDetails))
        }

        func prepareIndex(
            progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
        ) async throws -> Bool {
            guard checking else { return false }
            if buildInterruptions > 0 {
                return try lock.withLock {
                    buildCalls += 1
                    if buildCalls <= buildInterruptions { throw CancellationError() }
                    indexComplete = true
                    return true
                }
            }
            await progress(.init(phase: .indexing, completed: 1_234, total: 15_000))
            try await Task.sleep(for: .seconds(3_600))
            return false
        }

        func merge(
            _ requests: [ExactDuplicateMergeRequest], in run: ExactDuplicateMergeRun
        ) async -> [ExactDuplicateMergeAnswer] {
            await beforeMerge?()
            if let mergeDelay { try? await Task.sleep(for: mergeDelay) }
            if invalidatingMergeReloadFails {
                lock.withLock { reloadMustFail = true }
                return requests.map { ($0.group.id, .success(.skipped(.preselectionChanged))) }
            }
            let refuses = { [refusesKeep] (request: ExactDuplicateMergeRequest) -> Bool in
                guard refusesKeep, case .keptCarriesEvery = request.details else { return false }
                return true
            }
            let failure = lock.withLock {
                let failure = mergeFailure
                mergeFailure = nil
                let failedID = failure == nil ? nil : requests.first?.group.id
                groups.removeAll { group in
                    group.id != failedID && requests.contains { $0.group.id == group.id && !refuses($0) }
                }
                return failure
            }
            func answer(_ request: ExactDuplicateMergeRequest) -> Result<ExactDuplicateMergeOutcome, any Error> {
                if refuses(request) {
                    let others = request.group.members.filter { $0 != request.kept }
                    var kept = Dictionary(
                        uniqueKeysWithValues: others.map { ($0, ExactDuplicateKeepReason.keptWithItsGroup) })
                    if let shared = others.first { kept[shared] = .shared }
                    return .success(.merged(kept: request.kept, trashed: [], keptDuplicates: kept))
                }
                if let failure, request.group.id == requests.first?.group.id {
                    if failure == .notConnectedToInternet {
                        run.noteUnchangedFailures([request.group.id], network: .init(isReachable: false))
                    }
                    return .failure(URLError(failure))
                }
                return .success(
                    .merged(
                        kept: request.kept, trashed: request.group.members.filter { $0 != request.kept },
                        keptDuplicates: [:]))
            }
            return requests.map { ($0.group.id, answer($0)) }
        }
    }

    enum MobileFixtureError: Error, VideoPlaybackClassifiable {
        case bitmap
        case unavailable
        case pendingAccountPurge
        case rateLimited
        case networkFailure
        case permanentVideoFailure

        var videoPlaybackError: VideoPlaybackError? {
            switch self {
            case .rateLimited: .quotaOrRateLimited
            case .networkFailure: .networkUnavailable
            case .permanentVideoFailure: .decryptionFailed
            default: nil
            }
        }
    }

    /// Owned albums in memory, so UI tests can create albums and add photos without an account.
    final class MobileFixtureAlbums: AlbumCatalogBackend, AlbumWriteBackend, @unchecked Sendable {
        static let albumTitle = "Fixture Album"
        static let capabilities = AlbumCapabilities(
            canList: true, canCreate: true, canAddPhotos: true, canSetCover: false, canListSharedWithMe: true,
            canLeaveSharedAlbum: true, canReadMemberships: true)

        private let lock = NSLock()
        private let startsEmpty: Bool
        private let covered: [AlbumSummary]
        private var shared: [SharedAlbumSummary]
        private var failsNextAdd: Bool
        private var listError: (any Error)?
        private var createdAlbums: [(id: AlbumID, title: String)] = []
        private var members: [AlbumID: Set<PhotoUID>] = [:]

        /// `failsFirstAdd` adds only the first photo of the first add and reports the rest as failed.
        /// `hasManyAlbums` adds eight albums with covers and 19 shared albums, more than Collections shows at any width.
        init(startsEmpty: Bool = false, hasManyAlbums: Bool = false, failsFirstAdd: Bool = false) {
            self.startsEmpty = startsEmpty
            covered =
                hasManyAlbums
                ? (1...8).map { number in
                    AlbumSummary(
                        id: "fixture-covered-album-\(number)", title: "Trip \(number)", photoCount: number * 12,
                        coverPhotoID: nil,
                        coverPhotoUID: PhotoUID(
                            volumeID: "fixture", nodeID: "\(MobileSignedInFixture.sectionNames[0])-\(number)"))
                } : []
            shared =
                hasManyAlbums
                ? (1...19).map { number in
                    SharedAlbumSummary(
                        node: AlbumNodeIdentifier(volumeID: "fixture-shared", nodeID: "\(number)"),
                        title: "Family \(number)", photoCount: number, coverPhotoID: nil, owner: "Alex",
                        lastActivityTime: nil, isSharedByURL: false, isMetadataDegraded: false, role: .viewer)
                } : []
            failsNextAdd = failsFirstAdd
        }

        /// The photos of one album, for its route.
        func members(of albumID: AlbumID) -> Set<PhotoUID> {
            lock.withLock { members[albumID] ?? [] }
        }

        /// Both list reads throw `error` until it is nil again.
        func failListing(with error: (any Error)?) {
            lock.withLock { listError = error }
        }

        func listAlbums() async throws -> [AlbumSummary] {
            try lock.withLock {
                if let listError { throw listError }
                let first = startsEmpty ? [] : [(id: "fixture-album", title: Self.albumTitle)]
                return (first + createdAlbums).map { album in
                    AlbumSummary(
                        id: album.id, title: album.title, photoCount: members[album.id]?.count ?? 0, coverPhotoID: nil)
                } + covered
            }
        }
        func listSharedWithMeAlbums() async throws -> [SharedAlbumSummary] {
            try lock.withLock {
                if let listError { throw listError }
                return shared
            }
        }
        func leaveSharedAlbum(_ album: AlbumNodeIdentifier) async throws {
            lock.withLock { shared.removeAll { $0.node == album } }
        }
        func albumMemberships(for photoUIDs: [PhotoUID]) async throws -> [PhotoUID: Set<AlbumNodeIdentifier>] {
            let members = lock.withLock { self.members }
            return Dictionary(
                uniqueKeysWithValues: photoUIDs.map { uid in
                    let albums = Set(
                        members.compactMap { albumID, photos in
                            photos.contains(uid) ? AlbumNodeIdentifier(volumeID: uid.volumeID, nodeID: albumID) : nil
                        })
                    return (uid, albums)
                })
        }
        func createAlbum(name: String) async throws -> AlbumID {
            lock.withLock {
                let id = "fixture-created-album-\(createdAlbums.count)"
                createdAlbums.append((id: id, title: name))
                return id
            }
        }
        func deleteAlbum(albumID: AlbumID) async throws { throw MobileFixtureError.unavailable }
        func addPhotos(_ photoUIDs: [PhotoUID], to albumID: AlbumID) async throws {
            let failsNow = lock.withLock {
                let fails = failsNextAdd && photoUIDs.count > 1
                if fails { failsNextAdd = false }
                members[albumID, default: []].formUnion(fails ? Array(photoUIDs.prefix(1)) : photoUIDs)
                return fails
            }
            if failsNow {
                throw AlbumError.partialAdd(
                    succeeded: 1, total: photoUIDs.count, message: "The fixture refused all but the first photo.")
            }
        }
        func removePhotos(_ photoUIDs: [PhotoUID], from albumID: AlbumID) async throws {
            throw MobileFixtureError.unavailable
        }
        func setAlbumCover(albumID: AlbumID, photoUID: PhotoUID) async throws { throw MobileFixtureError.unavailable }
    }

    final class MobileFixtureTrashState: @unchecked Sendable {
        private let lock = NSLock()
        private var emptied = false

        var isEmptied: Bool {
            get { lock.withLock { emptied } }
            set { lock.withLock { emptied = newValue } }
        }
    }

    /// Every provider of the account backend, answered from memory. Media beyond thumbnails is unavailable, which
    /// the production viewer handles like an offline account.
    struct MobileFixtureBackend: PhotosBackend, LibraryChangeTokenProvider {
        let sections: [TimelineSection]
        let thumbnails: [PhotoUID: Data]
        /// The photos of an owned album; its route lists only these.
        var albumMembers: (@Sendable (AlbumID) -> Set<PhotoUID>)? = nil
        var timelineLoader: (@Sendable () async throws -> TimelineLoadSnapshot)? = nil
        var changeTokenLoader: (@Sendable () async throws -> String)? = nil
        var cachedTimelineLoader: (@Sendable () async -> CachedTimelineSnapshot?)? = nil
        var favoriteLoader: (@Sendable () async throws -> Set<PhotoUID>)? = nil
        var favoriteWriter: (@Sendable ([PhotoUID], Bool) async throws -> Void)? = nil
        var trashWriter: (@Sendable ([PhotoUID]) async throws -> Void)? = nil
        var trashEmptier: (@Sendable () async throws -> Void)? = nil
        var streamingAssetLoader: (@Sendable (PhotoUID) async throws -> StreamingVideoAsset)? = nil
        /// Overrides the empty default burst-group answer, for viewer share/export wiring tests.
        var burstGroupLoader: (@Sendable (PhotoUID) async throws -> [PhotoItem])? = nil
        /// Recently Deleted lists every fixture photo until it is emptied.
        let trashState = MobileFixtureTrashState()

        func loadTimeline() async throws -> [TimelineSection] { try await loadTimelineSnapshot().sections }
        func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
            if let timelineLoader { return try await timelineLoader() }
            return TimelineLoadSnapshot(sections: sections, validationToken: "fixture")
        }
        func libraryChangeToken() async throws -> String { try await changeTokenLoader?() ?? "fixture" }
        func cachedTimelineSnapshot() async -> CachedTimelineSnapshot? {
            guard let cachedTimelineLoader else { return nil }
            return await cachedTimelineLoader()
        }
        func timeline(filter: PhotoFilter) async throws -> [TimelineSection] {
            switch filter {
            case .tag(.raw):
                return []
            case .trash where trashState.isEmptied:
                return []
            case .album(let albumID, _):
                // An album shows only the photos added to it.
                let members = albumMembers?(albumID) ?? []
                return sections.compactMap { section in
                    let items = section.items.filter { members.contains($0.uid) }
                    return items.isEmpty
                        ? nil : TimelineSection(id: section.id, date: section.date, title: section.title, items: items)
                }
            default:
                return sections
            }
        }

        func thumbnail(for uid: PhotoUID) async throws -> Data {
            guard let data = thumbnails[uid] else { throw MobileFixtureError.unavailable }
            return data
        }

        func loadThumbnails(
            for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
        ) async -> ThumbnailBatchLoadResult {
            var missing: [PhotoUID: String] = [:]
            for uid in uids {
                if let data = thumbnails[uid] {
                    onLoaded(uid, data)
                } else {
                    missing[uid] = "fixture has no thumbnail"
                }
            }
            return ThumbnailBatchLoadResult(itemErrors: missing)
        }

        func preview(for uid: PhotoUID) async throws -> Data { try await thumbnail(for: uid) }
        func originalData(for uid: PhotoUID, onProgress: @escaping @Sendable (Double) -> Void) async throws -> Data {
            throw MobileFixtureError.unavailable
        }
        func streamOriginalBytes(
            for uid: PhotoUID, onChunk: @escaping @Sendable (Data) async throws -> Void,
            onProgress: @escaping @Sendable (Double) -> Void
        ) async throws {
            throw MobileFixtureError.unavailable
        }
        func writeOriginal(
            for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
        )
            async throws
        {
            guard uid.nodeID == MobileSignedInFixture.onThisDayMemories.first?.nodeID else {
                throw MobileFixtureError.unavailable
            }
            try await thumbnail(for: uid).write(to: destination)
            onProgress(1)
        }
        /// Without the scenario argument the video never prepares and fails in a changeable way, as before. With
        /// `-EncryptedMemoriesVideoFailureScenario` the first preparation hits a rate limit, which the viewer retries
        /// silently, the second fails in a way that a new attempt can change, and every later one fails for good.
        /// `-EncryptedMemoriesVideoNetworkScenario` runs the same course with a network failure as the first one.
        func makeStreamingAsset(for uid: PhotoUID) async throws -> StreamingVideoAsset {
            if let streamingAssetLoader { return try await streamingAssetLoader(uid) }
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains(MobileSignedInFixture.playableVideoArgument) {
                let clip = try await MobileFixturePlayableClip.shared.url()
                return StreamingVideoAsset(asset: AVURLAsset(url: clip), retaining: clip as NSURL)
            }
            if arguments.contains("-EncryptedMemoriesCancelledVideo") { throw CancellationError() }
            let networkScenario = arguments.contains("-EncryptedMemoriesVideoNetworkScenario")
            guard networkScenario || arguments.contains("-EncryptedMemoriesVideoFailureScenario") else {
                throw MobileFixtureError.unavailable
            }
            let attempt = streamingAttempts.withLock { count in
                count += 1
                return count
            }
            switch attempt {
            case 1: throw networkScenario ? MobileFixtureError.networkFailure : MobileFixtureError.rateLimited
            case 2: throw MobileFixtureError.unavailable
            default: throw MobileFixtureError.permanentVideoFailure
            }
        }
        private let streamingAttempts = OSAllocatedUnfairLock(initialState: 0)
        /// One line per read, for the UI test that counts them.
        private static func append(_ line: String, to file: URL) {
            guard let data = (line + "\n").data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: file)
            }
        }
        func prefetchEncrypted(for uid: PhotoUID) async throws {}
        private let infoReads = OSAllocatedUnfairLock(initialState: [String: Int]())
        func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
            if let scenario = MobileUITestLaunch.infoReadScenario {
                // The count and the log line share one lock: the viewer reads several photos at once.
                let read = infoReads.withLock { reads in
                    reads[uid.nodeID, default: 0] += 1
                    Self.append(uid.nodeID, to: scenario.log)
                    return reads[uid.nodeID, default: 0]
                }
                switch scenario.name {
                case "slowFirstReadFails":
                    if read == 1 {
                        try await Task.sleep(for: .seconds(3))
                        throw MobileFixtureError.unavailable
                    }
                case "firstReadFails":
                    if read == 1 { throw MobileFixtureError.unavailable }
                case "firstThreeReadsFail":
                    if read <= 3 { throw MobileFixtureError.unavailable }
                default: break
                }
            }
            guard uid.nodeID == MobileSignedInFixture.videoNodeID else {
                return PhotoMetadata(
                    filename: "\(uid.nodeID).jpg", mimeType: "image/jpeg", pixelWidth: 160, pixelHeight: 160)
            }
            return PhotoMetadata(
                filename: "\(uid.nodeID).mov", mimeType: "video/quicktime", pixelWidth: 160, pixelHeight: 160)
        }
        func burstGroup(containing uid: PhotoUID) async throws -> [PhotoItem] {
            try await burstGroupLoader?(uid) ?? []
        }
        func favoriteUIDs() async throws -> Set<PhotoUID> {
            try await favoriteLoader?() ?? []
        }
        func setFavorites(_ uids: [PhotoUID], _ favorite: Bool) async throws {
            try await favoriteWriter?(uids, favorite)
        }
        func saveToLibrary(_ uids: [PhotoUID]) async throws -> PhotoLibrarySaveResult {
            PhotoLibrarySaveResult(saved: Set(uids), failed: [])
        }
        func trash(_ uids: [PhotoUID]) async throws { try await trashWriter?(uids) }
        func restore(_ uids: [PhotoUID]) async throws {}
        func emptyTrash() async throws {
            try await trashEmptier?()
            trashState.isEmptied = true
        }
    }

    /// The fixture reverts at once, refuses every revert when the UI test passes `revertFixtureFails`, or refuses it
    /// only after the UI test created the gate file (`revertFixtureGateFile`).
    extension MobileFixtureBackend: EditedPhotoReverting {
        func revertToOriginal(of main: PhotoItem, original: PhotoItem) async throws {
            if let gate = MobileUITestLaunch.revertFixtureGateFile {
                while !FileManager.default.fileExists(atPath: gate.path) {
                    try await Task.sleep(for: .milliseconds(50))
                }
                throw MobileFixtureRevertRefused()
            }
            if MobileUITestLaunch.revertFixtureFails { throw MobileFixtureRevertRefused() }
        }
    }

    private struct MobileFixtureRevertRefused: Error {}

    /// Every fixture photo is an edit with an original, so the UI tests can show it; the video has none.
    extension MobileFixtureBackend: EditedPhotoOriginalProviding {
        func editedOriginal(of item: PhotoItem) async throws -> PhotoItem? {
            guard !item.isVideo else { return nil }
            return PhotoItem(
                uid: MobileSignedInFixture.editedOriginalUID, captureTime: item.captureTime, mediaType: "image/jpeg")
        }
    }
    /// The playable clip of `MobileSignedInFixture.playableVideoArgument`, written once per process.
    actor MobileFixturePlayableClip {
        static let shared = MobileFixturePlayableClip()
        private var written: URL?

        func url() async throws -> URL {
            if let written { return written }
            let short = ProcessInfo.processInfo.arguments.contains(MobileSignedInFixture.shortPlayableVideoArgument)
            // A system menu can hold XCTest for 60 seconds. A video that ends then can hide a missing stop.
            // Keep the 60 frames. Only the end-of-playback test needs the short clip.
            let url = try await Self.make(frameCount: short ? 8 : 60, secondsPerFrame: short ? 1 : 10)
            written = url
            return url
        }

        /// A grey 160 x 160 H.264 clip of `seconds` seconds in the temporary directory. The caller removes it when
        /// done.
        static func make(seconds: Int = 60) async throws -> URL {
            try await make(frameCount: seconds, secondsPerFrame: 1)
        }

        private static func make(frameCount: Int, secondsPerFrame: Int) async throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            defer { if writer.status == .writing { writer.cancelWriting() } }
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 160])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 160,
                ])
            writer.add(input)
            guard writer.startWriting() else { throw MobileFixtureError.unavailable }
            writer.startSession(atSourceTime: .zero)
            guard let pool = adaptor.pixelBufferPool else { throw MobileFixtureError.unavailable }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let frame = buffer else {
                throw MobileFixtureError.unavailable
            }
            CVPixelBufferLockBaseAddress(frame, [])
            if let address = CVPixelBufferGetBaseAddress(frame) {
                memset(address, 128, CVPixelBufferGetDataSize(frame))
            }
            CVPixelBufferUnlockBaseAddress(frame, [])
            for index in 0..<frameCount {
                // A loaded hosted runner can take minutes to accept a frame (#1723). The bound only ends a writer that
                // never takes it; a free runner takes each frame at once.
                let deadline = ContinuousClock.now.advanced(by: .seconds(600))
                while !input.isReadyForMoreMediaData, writer.status == .writing, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try Task.checkCancellation()
                let time = CMTime(value: Int64(index * secondsPerFrame), timescale: 1)
                guard input.isReadyForMoreMediaData, adaptor.append(frame, withPresentationTime: time) else {
                    throw MobileFixtureError.unavailable
                }
            }
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else { throw MobileFixtureError.unavailable }
            return url
        }
    }
#endif
