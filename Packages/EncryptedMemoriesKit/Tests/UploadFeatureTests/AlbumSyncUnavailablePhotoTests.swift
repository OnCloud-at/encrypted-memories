import AlbumSyncCore
import Foundation
import PhotosCore
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import UploadCore

/// An album sync ends while a photo of the album stays unavailable from Photos (#1719): the photos that are backed up
/// go into the Proton album, the unavailable photo is listed with its reason, and the next sync tries it again. The
/// photo library backup keeps waiting for such a photo with its regular retries. A photo whose backup was removed from
/// Proton Drive ends at once and names where the person chooses; after the choice, the next sync adds it (#1734).
///
/// The real album executor, backup runner, dedupe pipeline, identity manifest, link lookup and album sync runner run.
/// Only the PhotoKit scan, the resolver and the uploader are replaced.
final class AlbumSyncUnavailablePhotoTests: XCTestCase {
    /// The longest regular retry wait of the default runner configuration: the cap of the default retry policy.
    private let longestRegularRetryWait: TimeInterval = 900

    private var tempDir: URL!
    private var accountDir: URL!
    private var clock: BackupTestClock!
    private var manifestURL: URL!
    private var manifest: UploadIdentityManifestStore!
    private var mappingStore: AlbumSyncMappingStore!
    private var hasher: FakeHasher!
    private var checker: FakeChecker!
    private var resolver: ScriptedBackupResolver!
    private var uploader: MockUploader!
    private var journal: EditReplacementJournalFileStore!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("album-sync-unavailable-\(UUID().uuidString)", isDirectory: true)
        accountDir = tempDir.appendingPathComponent("account", isDirectory: true)
        try FileManager.default.createDirectory(at: accountDir, withIntermediateDirectories: true)
        // The scan dates its rows with the wall clock, so the runner's clock starts after it to find them due. A whole
        // second keeps the clock's sums free of the rounding of an arbitrary start.
        let wallClock = Date.timeIntervalSinceReferenceDate
        clock = BackupTestClock(start: Date(timeIntervalSinceReferenceDate: (wallClock + 60).rounded(.up)))
        manifestURL = tempDir.appendingPathComponent("upload-manifest.sqlite")
        manifest = try XCTUnwrap(UploadIdentityManifestStore(url: manifestURL))
        mappingStore = try XCTUnwrap(AlbumSyncMappingStore(url: tempDir.appendingPathComponent("mapping.sqlite")))
        hasher = FakeHasher()
        checker = FakeChecker()
        resolver = ScriptedBackupResolver(defaultModified: clock.now.addingTimeInterval(-3600))
        uploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
        journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: tempDir))
    }

    override func tearDownWithError() throws {
        manifest.close()
        journal = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func pipeline() -> UploadDedupePipeline {
        UploadDedupePipeline(
            store: manifest, hasher: hasher, checker: checker, replacementJournal: journal,
            now: { [clock] in clock!.now })
    }

    private func candidate(_ identifier: String) -> UploadBackupAssetCandidate {
        UploadBackupAssetCandidate(
            snapshot: UploadBackupAssetSnapshot(
                source: photoLibrarySource(identifier), revision: UploadBackupRevision(date: resolver.defaultModified),
                resourceCount: 1),
            originalFilename: "\(identifier).heic", byteCount: 4)
    }

    private func makeAlbumRunner(
        photos: [String], remote: AlbumSyncRecordingRemote
    ) throws -> (AlbumSyncRunner, UploadManifestRemoteLinkLookup) {
        let executor = PhotoAlbumBackupExecutor(
            accountDataDirectory: accountDir, databasePolicy: .conservative, identityResolver: pipeline(),
            uploader: uploader,
            resourceResolver: PhotosRequestTime(resolver: resolver, clock: clock),
            proofCatalog: FixedAlbumCandidates(items: photos.map(candidate)),
            runtimeSignals: .wiFiWithMobileDataOff, clock: clock, now: { [clock] in clock!.now })
        let lookup = try XCTUnwrap(UploadManifestRemoteLinkLookup(manifestURL: manifestURL, policy: .conservative))
        let runner = AlbumSyncRunner(
            localSource: EditScenarioAlbumSource(identifiers: photos), backup: executor, remoteOps: remote,
            linkLookup: lookup, mappingStore: mappingStore)
        return (runner, lookup)
    }

    /// Runs one album sync. A sync that has not ended by itself within 20 seconds is stopped and fails the test, so a
    /// sync that waits for good fails instead of hanging.
    private func syncEndingByItself(
        _ runner: AlbumSyncRunner, photos: [String], file: StaticString = #filePath, line: UInt = #line
    ) async throws -> AlbumSyncReport {
        let ended = StartSignal()
        let sync = Task {
            defer { ended.mark() }
            return try await runner.sync(
                album: LocalAlbumSummary(id: "album-1", title: "Trip", assetCount: photos.count))
        }
        let endedByItself = await pollUntil(timeout: .seconds(20)) { ended.isStarted }
        if !endedByItself { await runner.stop() }
        let result = await sync.result
        XCTAssertTrue(endedByItself, "the album sync waits for the unavailable photo for good", file: file, line: line)
        return try result.get()
    }

    private func makeUnavailable(_ identifier: String, stalledRequest: Bool) {
        resolver.set(
            .failure(UploadError.sourceUnavailable("\(identifier).heic", stalledRequest: stalledRequest), times: .max),
            for: identifier)
    }

    /// The row of `identifier` that the last album sync left in the album queue.
    private func scratchRow(_ identifier: String) throws -> UploadBackupSyncQueueEntry {
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: accountDir.appendingPathComponent(PhotoAlbumBackupExecutor.queueDatabaseFileName)))
        defer { queue.close() }
        return try XCTUnwrap(
            queue.entry(
                for: photoLibrarySource(identifier), revision: UploadBackupRevision(date: resolver.defaultModified)))
    }

    /// The record that the last album sync left on the row of `identifier` in the album queue: a wait for Photos,
    /// without an attempt.
    private func scratchRecord(_ identifier: String) throws -> BackupIssueRecord {
        let row = try scratchRow(identifier)
        XCTAssertEqual(row.state, .discovered, "the photo waits; it is no failure")
        XCTAssertEqual(row.attempts, 0)
        let record = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
        XCTAssertEqual(record.detail, BackupItemOutcome.sourceUnavailableDetail)
        return record
    }

    /// An album of only the unavailable photo: nothing else runs, so the test clock measures the sync's own waits. The
    /// sync asks Photos again with the regular retries until the next retry would end past the longest regular wait
    /// after the start of the wait (the first failure), then ends; the photo waits past that bound. Returns how long
    /// the sync ran after the start of the wait.
    @discardableResult
    private func assertAlbumSyncWaitsAtMostTheBound(
        stalledRequest: Bool, requests: Int
    ) async throws -> TimeInterval {
        makeUnavailable("cloud", stalledRequest: stalledRequest)
        let (runner, lookup) = try makeAlbumRunner(photos: ["cloud"], remote: AlbumSyncRecordingRemote())

        let report = try await syncEndingByItself(runner, photos: ["cloud"])
        await lookup.shutdown()

        XCTAssertEqual(resolver.resolveCount(for: "cloud"), requests, "sleeps \(clock.sleeps)")
        let record = try scratchRecord("cloud")
        let since = try XCTUnwrap(record.waitingSince)
        XCTAssertLessThanOrEqual(clock.now.timeIntervalSince(since), longestRegularRetryWait, "sleeps \(clock.sleeps)")
        XCTAssertGreaterThan(
            try XCTUnwrap(record.nextAttemptAt).timeIntervalSince(clock.now), longestRegularRetryWait,
            "the photo waits past the bound, so the drain ends without it")
        XCTAssertEqual(report.attached, 0)
        XCTAssertEqual(report.problems.map(\.reason), [L10n.string("backup.issue_source_unavailable")])
        return clock.now.timeIntervalSince(since)
    }

    func testAnAlbumSyncAsksPhotosForAnUnavailablePhotoOnlyWithinTheBound() async throws {
        // Retries after 1, 2, 4 ... 256 seconds, 511 seconds in all; the next one, after 512 seconds, would end 1,023
        // seconds after the start of the wait.
        let ran = try await assertAlbumSyncWaitsAtMostTheBound(stalledRequest: false, requests: 10)
        XCTAssertEqual(ran, 511, accuracy: 1)
    }

    func testAnAlbumSyncAsksPhotosForAPhotoWhoseRequestStallsOnlyWithinTheBound() async throws {
        // The first request fails after its one-minute no-progress bound; the wait starts then. The retry after five
        // minutes fails after its two-minute bound, and the next retry after ten minutes would end 17 minutes after the
        // start of the wait: past the bound, so the sync asks twice.
        let ran = try await assertAlbumSyncWaitsAtMostTheBound(stalledRequest: true, requests: 2)
        XCTAssertEqual(ran, 300 + 120, accuracy: 1, "the wait of five minutes and the second request's bound")
    }

    /// The other photo of the album uploads and goes into the Proton album, the unavailable photo is listed with its
    /// reason, and the next sync of the same runner runs and tries the photo again. While the other photo runs, a photo
    /// whose request stalled waits behind it without a request (#1674), so this test does not measure the bound.
    private func assertAlbumSyncAttachesTheOthersWhileAPhotoStaysUnavailable(stalledRequest: Bool) async throws {
        let photos = ["photo", "cloud"]
        makeUnavailable("cloud", stalledRequest: stalledRequest)
        let remote = AlbumSyncRecordingRemote()
        let (runner, lookup) = try makeAlbumRunner(photos: photos, remote: remote)

        let report = try await syncEndingByItself(runner, photos: photos)

        XCTAssertGreaterThan(resolver.resolveCount(for: "cloud"), 1, "the sync tries the photo again before it ends")
        XCTAssertGreaterThan(
            try XCTUnwrap(scratchRecord("cloud").nextAttemptAt).timeIntervalSince(clock.now), longestRegularRetryWait,
            "the photo waits past the bound, so the drain ends without it")
        // The photo that is backed up goes into the Proton album.
        XCTAssertEqual(uploader.requests.map(\.name), ["photo.heic"])
        XCTAssertEqual(remote.memberLinkIDs, ["node-photo.heic"])
        XCTAssertEqual(report.attached, 1)
        // The unavailable photo is listed with its reason, as not available for now.
        XCTAssertFalse(report.isFullySynced)
        XCTAssertEqual(report.unattachable, 1)
        XCTAssertEqual(report.problems.map(\.source?.identifier), ["cloud"])
        XCTAssertEqual(report.problems.first?.reason, L10n.string("backup.issue_source_unavailable"))
        XCTAssertEqual(report.problems.first?.filename, "cloud.heic")
        XCTAssertEqual(mappingStore.mapping(localAlbumID: "album-1")?.lastFailedCount, 1)

        // The next sync of the same runner runs and tries the photo again. Photos now hands it out.
        resolver.set(.standard, for: "cloud")
        let second = try await syncEndingByItself(runner, photos: photos)
        await lookup.shutdown()

        XCTAssertTrue(second.isFullySynced, "problems \(second.problems.map(\.reason))")
        XCTAssertEqual(uploader.requests.map(\.name), ["photo.heic", "cloud.heic"])
        XCTAssertEqual(remote.memberLinkIDs, ["node-photo.heic", "node-cloud.heic"])
    }

    func testAnAlbumSyncEndsWhileAPhotoStaysUnavailableAndAttachesTheOthers() async throws {
        try await assertAlbumSyncAttachesTheOthersWhileAPhotoStaysUnavailable(stalledRequest: false)
    }

    func testAnAlbumSyncEndsWhileAPhotosRequestKeepsStallingAndAttachesTheOthers() async throws {
        try await assertAlbumSyncAttachesTheOthersWhileAPhotoStaysUnavailable(stalledRequest: true)
    }

    // MARK: - A photo whose backup was removed from Proton Drive

    /// The photo was backed up and its backup was then removed from Proton Drive; the person has not chosen Back Up
    /// Again or Keep Deleted yet. The duplicate check asks for that choice. The album sync has no deletion journal, so
    /// it cannot ask: it ends the photo at once, without an attempt or a retry, and lists it calm with the reason and
    /// where the person chooses. The photo counts in no warning of the album. The other photo goes into the Proton
    /// album. After Back Up Again, the next sync of the same runner uploads the photo and adds it.
    ///
    /// `lastUploadInManifest`: before the sync, the upload manifest still names the removed upload, as after an edit
    /// of the photo. The duplicate check of the new version drops that link from the manifest, so the album sync does
    /// not try to attach the removed upload either. Otherwise only the deletion journal marks the earlier upload.
    private func assertAlbumSyncEndsAPhotoThatWaitsForTheDeletionChoice(lastUploadInManifest: Bool) async throws {
        let photos = ["photo", "gone"]
        let gone = photoLibrarySource("gone")
        if lastUploadInManifest {
            // An earlier version with other bytes: the duplicate check marks its upload as replaced (superseded).
            XCTAssertTrue(
                manifest.upsert(
                    UploadIdentityRecord(
                        source: gone, filename: "gone.heic", correctedName: "gone.heic", fileSize: 4,
                        modificationDate: resolver.defaultModified.addingTimeInterval(-86_400),
                        sha1Hex: "earlier-version", nameHash: "nh(gone.heic)", contentHash: "ch(earlier-version)",
                        hashKeyEpoch: "epoch", remoteVolumeID: "vol", remoteLinkID: "removed",
                        outcome: UploadIdentityManifestStore.Outcome.uploaded.rawValue,
                        updatedAt: resolver.defaultModified.addingTimeInterval(-86_400))))
        } else {
            try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "removed"), for: gone)
        }
        let remote = AlbumSyncRecordingRemote(removedLinkIDs: ["removed"])
        let (runner, lookup) = try makeAlbumRunner(photos: photos, remote: remote)

        let report = try await syncEndingByItself(runner, photos: photos)

        XCTAssertEqual(resolver.resolveCount(for: "gone"), 1, "no retry; sleeps \(clock.sleeps)")
        // Only the short pause between two passes; no retry wait, which starts at one second.
        XCTAssertTrue(clock.sleeps.allSatisfy { $0 < 1 }, "no retry wait; sleeps \(clock.sleeps)")
        let row = try scratchRow("gone")
        XCTAssertEqual(row.state, .failedPermanent)
        XCTAssertEqual(row.attempts, 0, "the choice uses no attempt")
        XCTAssertEqual(BackupIssueRecord.decode(row.lastError)?.kind, .deletedElsewhere)
        XCTAssertEqual(uploader.requests.map(\.name), ["photo.heic"])
        XCTAssertEqual(remote.memberLinkIDs, ["node-photo.heic"])
        XCTAssertEqual(report.attached, 1)
        XCTAssertEqual(report.attachFailed, 0, "no attach of the removed upload")
        // Listed, but counted in no warning: the album row stays calm.
        XCTAssertEqual(report.deletionChoices, 1)
        XCTAssertEqual(report.unattachable, 0)
        XCTAssertTrue(report.isFullySynced, "nothing asks the person in the album")
        let item = try XCTUnwrap(report.problems.first)
        XCTAssertEqual(report.problems.map(\.source?.identifier), ["gone"])
        XCTAssertEqual(item.issue, .deletedElsewhere)
        let pointer = L10n.string("albumsync.issue_deleted_elsewhere_choice")
        XCTAssertEqual(item.reason, L10n.string("backup.issue_deleted_elsewhere") + " " + pointer)
        // A final row shows no warning; the album list offers no action and no retry for it.
        XCTAssertTrue(item.isPermanent)
        XCTAssertFalse(item.isRetryable)
        XCTAssertFalse(item.isDismissable)
        XCTAssertEqual(mappingStore.mapping(localAlbumID: "album-1")?.lastFailedCount, 0)

        // The person chooses Back Up Again for this version in the photo backup.
        try journal.backUpAgain(revision: UploadBackupRevision(date: resolver.defaultModified), for: gone)
        let second = try await syncEndingByItself(runner, photos: photos)
        await lookup.shutdown()

        XCTAssertTrue(second.isFullySynced, "problems \(second.problems.map(\.reason))")
        XCTAssertEqual(second.problems, [])
        XCTAssertEqual(second.deletionChoices, 0)
        XCTAssertEqual(uploader.requests.map(\.name), ["photo.heic", "gone.heic"])
        XCTAssertEqual(remote.memberLinkIDs, ["node-photo.heic", "node-gone.heic"])
    }

    func testAnAlbumSyncEndsAPhotoThatWaitsForTheDeletionChoiceAtOnceAndAddsItAfterTheChoice() async throws {
        try await assertAlbumSyncEndsAPhotoThatWaitsForTheDeletionChoice(lastUploadInManifest: false)
    }

    func testAnAlbumSyncNamesTheDeletionChoiceWhenTheManifestStillNamesTheRemovedUpload() async throws {
        try await assertAlbumSyncEndsAPhotoThatWaitsForTheDeletionChoice(lastUploadInManifest: true)
    }

    /// A photo that waits for its deletion choice leaves only its own count. Another photo that is not in the album
    /// keeps its warning (#1734).
    func testAPhotoThatWaitsForTheDeletionChoiceLeavesTheWarningOfAnotherPhoto() async throws {
        let photos = ["gone", "cloud"]
        try journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "removed"), for: photoLibrarySource("gone"))
        makeUnavailable("cloud", stalledRequest: false)
        let (runner, lookup) = try makeAlbumRunner(photos: photos, remote: AlbumSyncRecordingRemote())

        let report = try await syncEndingByItself(runner, photos: photos)
        await lookup.shutdown()

        XCTAssertEqual(report.deletionChoices, 1)
        XCTAssertEqual(report.unattachable, 1, "the unavailable photo keeps its count")
        XCTAssertFalse(report.isFullySynced)
        XCTAssertEqual(mappingStore.mapping(localAlbumID: "album-1")?.lastFailedCount, 1)
        XCTAssertEqual(Set(report.problems.compactMap(\.source?.identifier)), ["gone", "cloud"])
    }

    // MARK: - The photo library backup keeps its waits

    /// The photo library drains only what is due (`eligibleOnly`). A photo that stays unavailable for much longer than
    /// the album bound keeps waiting with its regular retries, never longer than the longest regular wait, and uploads
    /// once Photos hands it out.
    func testThePhotoLibraryBackupKeepsWaitingForAPhotoThatStaysUnavailable() async throws {
        for stalledRequest in [false, true] {
            let name = stalledRequest ? "stalled" : "cloud"
            let queue = try XCTUnwrap(
                UploadBackupSyncQueueManifestStore(url: tempDir.appendingPathComponent("\(name)-queue.sqlite")))
            let state = try XCTUnwrap(
                UploadBackupStateManifestStore(url: tempDir.appendingPathComponent("\(name)-state.sqlite")))
            defer {
                queue.close()
                state.close()
            }
            let entry = UploadBackupSyncQueueEntry(
                source: photoLibrarySource(name), revision: UploadBackupRevision(date: resolver.defaultModified),
                originalFilename: "\(name).heic", byteCount: 4, state: .discovered, attempts: 0,
                updatedAt: clock.now.addingTimeInterval(-60))
            queue.upsert(entry)
            makeUnavailable(name, stalledRequest: stalledRequest)
            let runner = BackupSyncRunner(
                queue: queue, preflight: UploadBackupPreflightIndex(store: state, now: { [clock] in clock!.now }),
                resolver: resolver, identityResolver: pipeline(), uploader: uploader, tagAdder: SpyTagAdder(),
                throttleInputs: { .unconstrained }, clock: clock, now: { [clock] in clock!.now })

            let start = clock.now
            var waits: [TimeInterval] = []
            while clock.now.timeIntervalSince(start) < 3 * longestRegularRetryWait {
                _ = await runner.runUntilDrained(mode: .eligibleOnly)
                let row = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
                let record = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
                let next = try XCTUnwrap(record.nextAttemptAt)
                waits.append(next.timeIntervalSince(clock.now))
                clock.advance(by: next.timeIntervalSince(clock.now) + 1)
            }

            XCTAssertTrue(waits.allSatisfy { $0 > 0 && $0 <= longestRegularRetryWait }, "\(name): waits \(waits)")
            let row = try XCTUnwrap(queue.entry(for: entry.source, revision: entry.revision))
            XCTAssertEqual(row.state, .discovered, "\(name): the photo keeps waiting")
            XCTAssertEqual(row.attempts, 0, "\(name): a wait for Photos uses no attempt")
            let record = try XCTUnwrap(BackupIssueRecord.decode(row.lastError))
            XCTAssertEqual(record.detail, BackupItemOutcome.sourceUnavailableDetail)
            XCTAssertEqual(record.automaticRetryAttempt, waits.count, "\(name): every pass tried the photo again")
            XCTAssertEqual(resolver.resolveCount(for: name), waits.count)

            resolver.set(.standard, for: name)
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            XCTAssertEqual(try queue.entry(for: entry.source, revision: entry.revision)?.state, .completed)
        }
    }
}

/// The time that a Photos request takes. A request without progress fails only when its no-progress bound has passed:
/// one minute on the first try, one more minute after each earlier wait of the row, at most the three-minute inactivity
/// bound, as in the app (`PhotoLibraryResourceResolver.noProgressBound`). The test clock passes that time before such a
/// request fails; every other request takes no time.
private struct PhotosRequestTime: BackupResourceResolving {
    let resolver: ScriptedBackupResolver
    let clock: BackupTestClock

    private func passed<Value>(
        _ entry: UploadBackupSyncQueueEntry, _ request: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await request()
        } catch let error where BackupSyncRunner.isStalledSourceRequest(error) {
            clock.advance(
                by: PhotoLibraryResourceResolver.noProgressBound(
                    base: PhotoLibraryResourceResolver.notLocalNoProgressTimeout,
                    afterWaits: BackupSyncRunner.photosWaits(of: entry),
                    cap: PhotoKitResourceRequestLivenessGuard<Int>.defaultStallTimeout))
            throw error
        }
    }

    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        try await passed(entry) { try await resolver.resolve(entry) }
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission,
        omittingMissingPairedVideo: Bool,
        omittingMissingEditRecipe: BackupEditRecipeOmission
    ) async throws -> BackupResolvedResource? {
        try await passed(entry) {
            try await resolver.resolve(
                entry, onPreparationProgress: onPreparationProgress, readAdmission: readAdmission,
                omittingMissingPairedVideo: omittingMissingPairedVideo,
                omittingMissingEditRecipe: omittingMissingEditRecipe)
        }
    }
}
