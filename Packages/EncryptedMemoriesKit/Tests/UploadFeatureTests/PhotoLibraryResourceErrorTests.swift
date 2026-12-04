import Photos
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import PhotosCore
@testable import UploadCore

final class PhotoLibraryResourceErrorTests: XCTestCase {
    func testOnlyAPhotoThatAnAnsweringLibraryNoLongerListsLeavesTheCatalog() {
        // A library without access, on an offline volume or not loaded yet proves nothing about a photo.
        for listed in [true, false] {
            XCTAssertFalse(
                PhotoLibraryResourceResolver.photosNoLongerLists(
                    "asset", libraryAnswers: { false }, listsAsset: { _ in listed }))
        }
        // A photo that Photos still lists, for example a series photo of another main photo, stays.
        XCTAssertFalse(
            PhotoLibraryResourceResolver.photosNoLongerLists(
                "asset", libraryAnswers: { true }, listsAsset: { _ in true }))
        var asked: [String] = []
        XCTAssertTrue(
            PhotoLibraryResourceResolver.photosNoLongerLists(
                "asset", libraryAnswers: { true },
                listsAsset: {
                    asked.append($0)
                    return false
                }))
        XCTAssertEqual(asked, ["asset"], "Photos is asked about this photo")
    }

    func testAnUnreadableResourceOfAListedPhotoIsCheckedAgainBeforeItCountsAsMissing() {
        // The asset still exists; only its file cannot be read. It takes the checks of a missing resource, so it
        // never leaves the queue and returns through catalog recovery on every pass.
        for code in [PHPhotosError.Code.identifierNotFound, .invalidResource] {
            let native = NSError(domain: PHPhotosErrorDomain, code: code.rawValue)

            let normalized = PhotoLibraryResourceResolver.normalizedPhotoKitError(native, filename: "IMG_0001.jpeg")

            XCTAssertEqual(normalized as? UploadError, .sourceReportedMissing("IMG_0001.jpeg"), "\(code)")
        }
    }

    func testALiveAssetWithoutItsMainFileIsCheckedAgainButASeriesPhotoOfAnotherMainHasNoWork() throws {
        func info(_ roles: [PhotoBackupAssetInfo.Resource.Role]) -> PhotoBackupAssetInfo {
            PhotoBackupAssetInfo(
                localIdentifier: "asset", creationDate: Date(timeIntervalSince1970: 100),
                modificationDate: Date(timeIntervalSince1970: 200), pixelWidth: 10, pixelHeight: 10,
                durationSeconds: 0, isLivePhoto: false, isVideo: false,
                resources: roles.map { .init(role: $0, originalFilename: "IMG_0003.HEIC", mimeType: "image/heic") })
        }

        XCTAssertNotNil(
            try PhotoLibraryResourceResolver.livePlan(for: info([.originalPhoto]), filename: "IMG_0003.HEIC"))
        XCTAssertNil(
            try PhotoLibraryResourceResolver.livePlan(
                for: info([.originalPhoto, .burstMainReference]), filename: "IMG_0003.HEIC"),
            "a series photo of another main photo has no backup work of its own")
        XCTAssertThrowsError(
            try PhotoLibraryResourceResolver.livePlan(for: info([.adjustmentData]), filename: "IMG_0003.HEIC")
        ) { error in
            XCTAssertEqual(error as? UploadError, .sourceReportedMissing("IMG_0003.HEIC"))
        }
    }

    /// The plan of an edited Live Photo: a rendered primary, the edit's original, its adjustment recipe, and the
    /// paired video.
    private func editedPhotoPlan(livePlaybackOff: Bool = false) throws -> PhotoBackupExportPlan {
        let resources: [PhotoBackupAssetInfo.Resource] = [
            .init(role: .fullSizePhoto, originalFilename: "FullSizeRender.jpg", mimeType: "image/jpeg"),
            .init(role: .originalPhoto, originalFilename: "IMG_0004.HEIC", mimeType: "image/heic"),
            .init(role: .adjustmentData, originalFilename: "Adjustments.plist", mimeType: nil),
            .init(role: .pairedVideo, originalFilename: "IMG_0004.MOV", mimeType: "video/quicktime"),
        ]
        return try XCTUnwrap(
            PhotoBackupAssetPlanner.exportPlan(
                for: PhotoBackupAssetInfo(
                    localIdentifier: "asset", creationDate: Date(timeIntervalSince1970: 100),
                    modificationDate: Date(timeIntervalSince1970: 200), pixelWidth: 10, pixelHeight: 10,
                    durationSeconds: 0, isLivePhoto: !livePlaybackOff, isVideo: false, resources: resources,
                    hasAdjustments: true, livePlaybackOff: livePlaybackOff)))
    }

    /// `allowed` sets both rules to their last check; `video` and `recipe` set each rule on its own.
    private func omits(
        _ item: PhotoBackupExportPlan.Item, _ error: any Error, allowed: Bool = true, video: Bool? = nil,
        recipe: BackupEditRecipeOmission? = nil, missingOnDevice: Bool = false
    ) -> Bool {
        PhotoLibraryResourceResolver.omitsSecondary(
            item, failingWith: error, omittingMissingPairedVideo: video ?? allowed,
            omittingMissingEditRecipe: recipe ?? (allowed ? .whenReportedMissing : .never),
            missingOnDevice: missingOnDevice)
    }

    func testOnlyTheLivePhotoVideoThatPhotosReportsMissingOnTheLastCheckIsLeftOut() throws {
        let live = try editedPhotoPlan()
        let video = try XCTUnwrap(live.secondaries.first { $0.sourceResource == .livePairedVideo })
        let missing = UploadError.sourceReportedMissing(video.uploadFilename)

        XCTAssertTrue(omits(video, missing))
        XCTAssertTrue(
            omits(video, photoKitFailure(.missingResource, for: video.uploadFilename)),
            "PhotoKit's missing resource, as the identity pass reports it")
        XCTAssertFalse(omits(video, missing, allowed: false), "before the last check the video keeps its failure")
        // Each rule answers for its own resource: the recipe rule never leaves the video out.
        XCTAssertFalse(omits(video, missing, video: false, recipe: .whenReportedMissing, missingOnDevice: true))
        XCTAssertTrue(omits(video, missing, video: true, recipe: .never))
        // A video that waits for iCloud, a denied read, or any other failure keeps its handling.
        for error: any Error in [
            UploadError.sourceUnavailable(video.uploadFilename), UploadError.permissionDenied(video.uploadFilename),
            UploadError.fileMissing(video.uploadFilename), UploadError.backend("read failed"), CancellationError(),
            photoKitFailure(.networkAccessRequired, for: video.uploadFilename),
        ] {
            XCTAssertFalse(omits(video, error), "\(error)")
        }
        // Every other resource keeps its failure: the edit's original, a series photo, and the video of a photo
        // whose Live effect is off, which carries no Live Photo tag. The edit recipe has its own test.
        let others = live.secondaries.filter { $0.sourceResource != .livePairedVideo && $0.role != .adjustmentData }
        XCTAssertEqual(others.count, 1)
        let liveOffVideo = try XCTUnwrap(
            try editedPhotoPlan(livePlaybackOff: true).secondaries.first { $0.role == .pairedVideo })
        XCTAssertNotEqual(liveOffVideo.sourceResource, .livePairedVideo)
        let member = PhotoBackupExportPlan.Item(
            role: .burstMember, uploadFilename: "IMG_0005.HEIC", mimeType: "image/heic",
            sourceResource: .burstMember(ordinal: 0))
        for item in others + [liveOffVideo, member, live.primary] {
            XCTAssertFalse(omits(item, UploadError.sourceReportedMissing(item.uploadFilename)), item.uploadFilename)
        }
    }

    func testTheEditRecipeThatPhotosReportsMissingIsLeftOutAsTheRunnerAllows() throws {
        let edited = try editedPhotoPlan()
        let recipe = try XCTUnwrap(edited.secondaries.first { $0.role == .adjustmentData })
        let missing = UploadError.sourceReportedMissing(recipe.uploadFilename)

        XCTAssertTrue(omits(recipe, missing), "the last check backs the photo up without its edit recipe")
        XCTAssertTrue(
            omits(recipe, photoKitFailure(.missingResource, for: recipe.uploadFilename)),
            "PhotoKit's missing resource, as the identity pass reports it")
        XCTAssertFalse(omits(recipe, missing, allowed: false), "an album backup keeps the recipe's failure")
        XCTAssertFalse(
            omits(recipe, missing, allowed: false, missingOnDevice: true), "also when the device reports it missing")
        // Each rule answers for its own resource: the video rule never leaves the recipe out.
        XCTAssertFalse(omits(recipe, missing, video: true, recipe: .never, missingOnDevice: true))
        XCTAssertTrue(omits(recipe, missing, video: false, recipe: .whenReportedMissing))
        // A recipe that waits for iCloud, a denied read, or any other failure keeps its handling.
        for error: any Error in [
            UploadError.sourceUnavailable(recipe.uploadFilename),
            UploadError.permissionDenied(recipe.uploadFilename),
            UploadError.fileMissing(recipe.uploadFilename), UploadError.backend("read failed"), CancellationError(),
            photoKitFailure(.networkAccessRequired, for: recipe.uploadFilename),
        ] {
            XCTAssertFalse(omits(recipe, error), "\(error)")
        }
        // Only the recipe is admissible besides the Live Photo video: the edit's original, an adjustment
        // base photo, the primary render, and a series photo keep their failure.
        let others = edited.secondaries.filter { $0.role != .adjustmentData && $0.role != .pairedVideo }
        XCTAssertEqual(others.count, 1)
        let basePhoto = PhotoBackupExportPlan.Item(
            role: .adjustmentBasePhoto, uploadFilename: "AdjustmentBase.jpg", mimeType: "image/jpeg",
            sourceResource: .photoKit(role: "adjustmentBasePhoto", ordinal: 0))
        for item in others + [basePhoto, edited.primary] {
            XCTAssertFalse(omits(item, UploadError.sourceReportedMissing(item.uploadFilename)), item.uploadFilename)
        }
    }

    func testARecipeMissingOnTheDeviceIsLeftOutOnTheFirstCheck() throws {
        let edited = try editedPhotoPlan()
        let recipe = try XCTUnwrap(edited.secondaries.first { $0.role == .adjustmentData })
        let missing = photoKitFailure(.missingResource, for: recipe.uploadFilename)

        XCTAssertTrue(
            omits(recipe, missing, video: false, recipe: .whenMissingOnDevice, missingOnDevice: true),
            "the read on the device reported the recipe missing, and so did the read from iCloud")
        // Only the recipe: the edit's original and the video keep their failure on the first check.
        for item in edited.secondaries where item.role != .adjustmentData {
            XCTAssertFalse(
                omits(
                    item, UploadError.sourceReportedMissing(item.uploadFilename), video: false,
                    recipe: .whenMissingOnDevice, missingOnDevice: true), item.uploadFilename)
        }
        // Another failure of the read from iCloud keeps its handling.
        XCTAssertFalse(
            omits(
                recipe, photoKitFailure(.networkError, for: recipe.uploadFilename), video: false,
                recipe: .whenMissingOnDevice, missingOnDevice: true))
    }

    func testARecipeThatOnlyTheReadFromICloudReportsMissingKeepsItsChecks() throws {
        let edited = try editedPhotoPlan()
        let recipe = try XCTUnwrap(edited.secondaries.first { $0.role == .adjustmentData })
        // The read on the device said the recipe is in iCloud; the read from iCloud then stopped with 3303.
        let missing = photoKitFailure(.missingResource, for: recipe.uploadFilename)

        XCTAssertFalse(
            omits(recipe, missing, video: false, recipe: .whenMissingOnDevice, missingOnDevice: false),
            "a download that stops part-way reports the same, so the recipe keeps its checks")
        XCTAssertTrue(
            omits(recipe, missing, video: false, recipe: .whenReportedMissing, missingOnDevice: false),
            "the last check leaves it out")
    }

    func testOnlyPhotoKitsMissingResourceCountsAsMissingOnTheDevice() {
        XCTAssertTrue(
            PhotoLibraryResourceResolver.reportsMissingResource(
                NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.missingResource.rawValue)))
        for code: PHPhotosError.Code in [.networkAccessRequired, .networkError, .identifierNotFound, .invalidResource] {
            XCTAssertFalse(
                PhotoLibraryResourceResolver.reportsMissingResource(
                    NSError(domain: PHPhotosErrorDomain, code: code.rawValue)), "\(code)")
        }
        XCTAssertFalse(
            PhotoLibraryResourceResolver.reportsMissingResource(
                NSError(domain: NSCocoaErrorDomain, code: PHPhotosError.Code.missingResource.rawValue)))
    }

    private func photoKitFailure(_ code: PHPhotosError.Code, for name: String) -> any Error {
        PhotoLibraryResourceResolver.normalizedPhotoKitError(
            NSError(domain: PHPhotosErrorDomain, code: code.rawValue), filename: name)
    }

    func testAMissingPhotoKitResourceIsCheckedAgainBeforeThePhotoCountsAsGone() {
        // A download from iCloud that stops part-way can report a missing resource too.
        let native = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.missingResource.rawValue)

        let normalized = PhotoLibraryResourceResolver.normalizedPhotoKitError(native, filename: "IMG_0001.jpeg")

        XCTAssertEqual(normalized as? UploadError, .sourceReportedMissing("IMG_0001.jpeg"))
        XCTAssertFalse(BackupSyncRunner.isTransientNetwork(normalized))
    }

    func testPhotoKitWaitsAreSourceWaitsNotProtonConnectionFailures() {
        let codes: [PHPhotosError.Code] = [
            .networkAccessRequired, .networkError, .libraryVolumeOffline, .operationInterrupted,
        ]
        for code in codes {
            let native = NSError(
                domain: PHPhotosErrorDomain, code: code.rawValue, userInfo: [NSLocalizedDescriptionKey: "offline"])

            let normalized = PhotoLibraryResourceResolver.normalizedPhotoKitError(native, filename: "IMG_0002.mov")

            XCTAssertEqual(normalized as? UploadError, .sourceUnavailable("IMG_0002.mov"), "\(code)")
            // The wait is about Photos: it must not lower the upload concurrency for photos on the device.
            XCTAssertFalse(BackupSyncRunner.isTransientNetwork(normalized), "\(code) is no connection failure")
        }
    }

    func testPhotoKitRequestActivityExtendsItsStallDeadline() async throws {
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let liveness = PhotoKitResourceRequestLivenessGuard<Int>(
            stallTimeout: 180,
            pollInterval: 5,
            automaticallyStartsWatchdog: false,
            now: { clock.value },
            cancelRequest: { cancellations.record($0) }
        )
        let request = Task {
            try await liveness.waitForCompletion { 41 }
        }
        while !liveness.hasRegisteredRequest { await Task.yield() }

        clock.advance(by: 179)
        XCTAssertFalse(liveness.checkForStall())
        liveness.markActivity()
        clock.advance(by: 179)
        XCTAssertFalse(liveness.checkForStall())

        liveness.complete(error: nil)
        try await request.value
        XCTAssertEqual(cancellations.values, [])
    }

    func testStalledPhotoKitRequestReleasesHeavyPermitAndRetriesAsTransport() async throws {
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let liveness = PhotoKitResourceRequestLivenessGuard<Int>(
            stallTimeout: 180,
            pollInterval: 5,
            automaticallyStartsWatchdog: false,
            now: { clock.value },
            cancelRequest: { cancellations.record($0) }
        )
        let coordinator = LibraryResourceCoordinator(runtimeState: LibraryRuntimeState())
        let work = LibraryWorkRequest(
            workload: .backupMaterialization,
            intent: .automatic,
            memoryClass: .large
        )
        let stalled = Task {
            try await coordinator.withHeavyPermit(work) { _ in
                try await liveness.waitForCompletion { 42 }
            }
        }
        while !liveness.hasRegisteredRequest { await Task.yield() }
        let following = Task {
            try await coordinator.withHeavyPermit(work) { _ in "continued" }
        }

        clock.advance(by: 180)
        XCTAssertTrue(liveness.checkForStall())
        do {
            try await stalled.value
            XCTFail("expected PhotoKit inactivity timeout")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
            XCTAssertTrue(BackupSyncRunner.isTransientNetwork(error))
        }
        let followingResult = try await following.value
        XCTAssertEqual(followingResult, "continued")
        XCTAssertEqual(cancellations.values, [42])

        // A late native completion after cancellation is ignored and cannot double-resume.
        liveness.complete(error: nil)
        XCTAssertEqual(cancellations.values, [42])
    }

    func testCancellingPhotoKitWaitResumesWithoutNativeCompletion() async {
        let cancellations = RequestCancellations()
        let liveness = PhotoKitResourceRequestLivenessGuard<Int>(
            automaticallyStartsWatchdog: false,
            cancelRequest: { cancellations.record($0) }
        )
        let request = Task {
            try await liveness.waitForCompletion { 43 }
        }
        while !liveness.hasRegisteredRequest { await Task.yield() }

        request.cancel()
        do {
            try await request.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation itself resumes the callback bridge.
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(cancellations.values, [43])
    }
}

private final class ManualUptime: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TimeInterval = 0

    var value: TimeInterval { lock.withLock { stored } }

    func advance(by interval: TimeInterval) {
        lock.withLock { stored += interval }
    }
}

private final class RequestCancellations: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Int] = []

    func record(_ requestID: Int) {
        lock.withLock { stored.append(requestID) }
    }

    var values: [Int] { lock.withLock { stored } }
}
