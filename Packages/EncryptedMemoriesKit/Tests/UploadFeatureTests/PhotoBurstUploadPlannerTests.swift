import Foundation
import PhotoLibraryBackupAdapter
import XCTest

@testable import UploadCore

/// Series (burst) upload planning over platform-neutral descriptions: no PhotoKit, no photo access.
final class PhotoBurstUploadPlannerTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    /// The series that every test plans; a photo's own identifier can differ from it (#1625).
    private let series = "SERIES"

    private func asset(
        _ number: Int,
        ownSeries: String? = "SERIES",
        shownOnItsOwn: Bool = false,
        userPick: Bool = false,
        representsBurst: Bool = false,
        filename: String? = nil,
        resources: [PhotoBackupAssetInfo.Resource]? = nil
    ) -> PhotoBurstAssetDescriptor {
        let name = filename ?? String(format: "IMG_%04d.HEIC", number)
        return PhotoBurstAssetDescriptor(
            info: PhotoBackupAssetInfo(
                localIdentifier: "asset-\(number)",
                creationDate: baseDate.addingTimeInterval(Double(number) * 0.1),
                modificationDate: baseDate.addingTimeInterval(100),
                pixelWidth: 4032, pixelHeight: 3024, durationSeconds: 0,
                isLivePhoto: false, isVideo: false,
                resources: resources ?? [.init(role: .originalPhoto, originalFilename: name, mimeType: "image/heic")]
            ),
            burstIdentifier: ownSeries,
            isUserPick: userPick,
            representsBurst: representsBurst,
            isShownOnItsOwn: shownOnItsOwn
        )
    }

    // MARK: Main photo choice

    func testUserPickIsTheMainPhotoBeforeTheRepresentative() throws {
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [
                    asset(1, representsBurst: true), asset(2), asset(3, userPick: true),
                ]))
        XCTAssertEqual(plan.mainLocalIdentifier, "asset-3")
        XCTAssertEqual(plan.members.map(\.localIdentifier), ["asset-1", "asset-2"])
    }

    func testEarliestUserPickWinsWhenTheUserPickedSeveral() throws {
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [
                    asset(4, userPick: true), asset(1, representsBurst: true), asset(2, userPick: true), asset(3),
                ]))
        XCTAssertEqual(plan.mainLocalIdentifier, "asset-2", "the choice must not depend on the fetch order")
    }

    func testRepresentativeIsTheFallbackAndTheFirstPhotoIsTheLastResort() throws {
        let representative = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series, fetched: [asset(1), asset(2, representsBurst: true), asset(3)]))
        XCTAssertEqual(representative.mainLocalIdentifier, "asset-2")

        let unmarked = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(forSeries: series, fetched: [asset(3), asset(1), asset(2)]))
        XCTAssertEqual(unmarked.mainLocalIdentifier, "asset-1")
    }

    // MARK: Member grouping

    func testEveryOtherExportablePhotoIsAMemberInOrdinalOrder() throws {
        let broken = asset(
            5, resources: [.init(role: .adjustmentData, originalFilename: "Adjustments.plist", mimeType: nil)])
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [
                    asset(10), asset(2, representsBurst: true), broken, asset(9),
                ]))
        XCTAssertEqual(
            plan.members.map(\.uploadFilename), ["IMG_0009.HEIC", "IMG_0010.HEIC"],
            "members follow the numeric filename order that assigns their resource ordinals")
        XCTAssertFalse(plan.members.contains { $0.localIdentifier == "asset-5" }, "a photo without bytes is skipped")
    }

    func testMembersWithTheSameFilenameStayDistinct() throws {
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [
                    asset(1, representsBurst: true, filename: "MAIN.HEIC"),
                    asset(2, filename: "SAME.HEIC"), asset(3, filename: "same.heic"),
                ]))
        XCTAssertEqual(Set(plan.members.map { $0.uploadFilename.lowercased() }).count, 2)
    }

    func testASinglePhotoIsNotASeries() {
        XCTAssertNil(PhotoBurstUploadPlanner.plan(forSeries: series, fetched: [asset(1, representsBurst: true)]))
        XCTAssertNil(PhotoBurstUploadPlanner.plan(forSeries: series, fetched: []))
    }

    func testMainPhotoCarriesItsMembersAsRelatedResources() throws {
        let assets = [asset(1, representsBurst: true), asset(2), asset(3)]
        let plan = try XCTUnwrap(PhotoBurstUploadPlanner.plan(forSeries: series, fetched: assets))
        let main = PhotoBurstUploadPlanner.applying(plan, to: assets[0].info)

        let export = try XCTUnwrap(PhotoBackupAssetPlanner.exportPlan(for: main))
        XCTAssertEqual(export.primary.uploadFilename, "IMG_0001.HEIC")
        XCTAssertEqual(export.secondaries.map(\.uploadFilename), ["IMG_0002.HEIC", "IMG_0003.HEIC"])
        XCTAssertEqual(
            export.secondaries.map(\.sourceResource), [.burstMember(ordinal: 0), .burstMember(ordinal: 1)])
        XCTAssertTrue(export.secondaries.allSatisfy { $0.sourceResource.isBurstMember })
        XCTAssertEqual(PhotoBackupAssetPlanner.candidate(for: main)?.snapshot.resourceCount, 3)
    }

    func testOnlyTheMainPhotoIsABackupCandidate() throws {
        // PhotoKit's default fetch returns the representative and every user pick, so both surface as assets.
        let assets = [asset(1, representsBurst: true), asset(2, userPick: true), asset(3)]
        let plan = try XCTUnwrap(PhotoBurstUploadPlanner.plan(forSeries: series, fetched: assets))

        let representative = PhotoBurstUploadPlanner.applying(plan, to: assets[0].info)
        XCTAssertNil(
            PhotoBackupAssetPlanner.candidate(for: representative),
            "a second standalone upload of a member would break the series relation")
        let userPick = PhotoBurstUploadPlanner.applying(plan, to: assets[1].info)
        XCTAssertNotNil(PhotoBackupAssetPlanner.candidate(for: userPick))
    }

    func testSeriesRoleSurvivesTheCatalogRoundTrip() throws {
        let assets = [asset(1, representsBurst: true), asset(2), asset(3)]
        let plan = try XCTUnwrap(PhotoBurstUploadPlanner.plan(forSeries: series, fetched: assets))
        for descriptor in assets {
            let info = PhotoBurstUploadPlanner.applying(plan, to: descriptor.info)
            let replayed = PhotoLibraryCatalogMapper.info(
                for: PhotoLibraryCatalogMapper.entry(for: info, observedAt: baseDate))
            XCTAssertEqual(
                PhotoBackupAssetPlanner.candidate(for: replayed)?.snapshot,
                PhotoBackupAssetPlanner.candidate(for: info)?.snapshot,
                "a queue replay from the catalog must plan the same compound as the PhotoKit scan")
        }
    }

    // MARK: Migration of a series that an earlier build uploaded as one plain photo

    func testRepresentativeBackedUpAloneIsQueuedAgainForItsMissingMembers() async throws {
        let assets = [asset(1, representsBurst: true), asset(2), asset(3)]
        let plan = try XCTUnwrap(PhotoBurstUploadPlanner.plan(forSeries: series, fetched: assets))
        let uploadedAlone = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: assets[0].info))
        let asSeries = try XCTUnwrap(
            PhotoBackupAssetPlanner.candidate(for: PhotoBurstUploadPlanner.applying(plan, to: assets[0].info)))

        XCTAssertEqual(asSeries.snapshot.source, uploadedAlone.snapshot.source, "the same asset, never a new one")
        XCTAssertNotEqual(
            PhotoLibraryCatalogMapper.entry(for: assets[0].info, observedAt: baseDate).contentFingerprint,
            PhotoLibraryCatalogMapper.entry(
                for: PhotoBurstUploadPlanner.applying(plan, to: assets[0].info), observedAt: baseDate
            ).contentFingerprint,
            "the catalog must report the asset as changed although PhotoKit did not move its dates")

        let index = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        try await index.markBackedUp(uploadedAlone.snapshot)
        let decision = try await index.classify(asSeries.snapshot)
        XCTAssertEqual(
            decision, .needsBackendCheck(.unseenEditRevision),
            "an already backed up representative must re-open, so the runner uploads only the missing members")
    }

    func testCompleteSeriesIsNotQueuedAgain() async throws {
        let assets = [asset(1, representsBurst: true), asset(2)]
        let plan = try XCTUnwrap(PhotoBurstUploadPlanner.plan(forSeries: series, fetched: assets))
        let series = try XCTUnwrap(
            PhotoBackupAssetPlanner.candidate(for: PhotoBurstUploadPlanner.applying(plan, to: assets[0].info)))
        let index = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        try await index.markBackedUp(series.snapshot)

        let decision = try await index.classify(series.snapshot)
        XCTAssertEqual(decision, .alreadyBackedUp)
    }

    // MARK: Photos that the series fetch returns but that name no series themselves (#1625)

    func testAFetchedPhotoWithoutItsOwnSeriesIdentifierIsNotAMember() throws {
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [
                    asset(1, representsBurst: true), asset(2), asset(3, ownSeries: nil, shownOnItsOwn: true), asset(4),
                ]))
        XCTAssertEqual(plan.mainLocalIdentifier, "asset-1")
        XCTAssertEqual(
            plan.members.map(\.localIdentifier), ["asset-2", "asset-4"],
            "Photos shows the photo on its own, so it backs up on its own and never as a member")
    }

    func testAFetchedPhotoOfAnotherSeriesIsNotAMember() throws {
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [
                    asset(1, representsBurst: true), asset(2, ownSeries: "OTHER", shownOnItsOwn: true), asset(3),
                ]))
        XCTAssertEqual(plan.members.map(\.localIdentifier), ["asset-3"])
    }

    func testAPhotoWithoutItsOwnSeriesIdentifierNeverBecomesTheMain() throws {
        // No pick and no representative: the earliest photo of the series is the main, and the earliest
        // fetched photo names no series.
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [
                    asset(0, ownSeries: nil, shownOnItsOwn: true), asset(1), asset(2), asset(3),
                ]))
        XCTAssertEqual(plan.mainLocalIdentifier, "asset-1")
        XCTAssertEqual(plan.members.map(\.localIdentifier), ["asset-2", "asset-3"])
    }

    func testASeriesWhoseOnlyOtherPhotoNamesNoSeriesIsNoSeries() {
        XCTAssertNil(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [
                    asset(1, representsBurst: true), asset(2, ownSeries: nil, shownOnItsOwn: true),
                ]),
            "the representative alone uploads as a plain photo")
    }

    func testAPhotoThatReportsTheSeriesIdentifierStaysAMemberWithoutAPick() throws {
        // If PhotoKit reports the identifier for a photo without a pick, nothing changes for it.
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(forSeries: series, fetched: [asset(1, representsBurst: true), asset(2)]))
        XCTAssertEqual(plan.members.map(\.localIdentifier), ["asset-2"])
    }

    func testAHiddenFrameWithoutItsOwnSeriesIdentifierStaysAMember() throws {
        // Photos hides the frame in the collapsed series, so it belongs to the series whatever its own identifier says.
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series, fetched: [asset(1, representsBurst: true), asset(2, ownSeries: nil), asset(3)]))
        XCTAssertEqual(plan.members.map(\.localIdentifier), ["asset-2", "asset-3"])
    }

    func testAHiddenFrameWithAnotherSeriesIdentifierStaysAMember() throws {
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series, fetched: [asset(1, representsBurst: true), asset(2, ownSeries: "OTHER")]))
        XCTAssertEqual(plan.members.map(\.localIdentifier), ["asset-2"])
    }

    func testAPhotoThatNamesTheSeriesStaysAMemberAlsoWhenItIsShownOnItsOwn() throws {
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [asset(1, representsBurst: true), asset(2, shownOnItsOwn: true, userPick: true)]))
        XCTAssertEqual(plan.mainLocalIdentifier, "asset-2", "a user pick that Photos shows stays the main")
        XCTAssertEqual(plan.members.map(\.localIdentifier), ["asset-1"])
    }

    func testAHiddenFrameWithoutItsOwnSeriesIdentifierNeverBecomesTheMain() throws {
        // No pick and no representative: the earliest photo that names the series is the main.
        let plan = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [asset(0, ownSeries: nil), asset(1), asset(2, ownSeries: "OTHER"), asset(3)]))
        XCTAssertEqual(plan.mainLocalIdentifier, "asset-1")
        XCTAssertEqual(plan.members.map(\.localIdentifier), ["asset-0", "asset-2", "asset-3"])
    }

    func testAPickOrRepresentativeThatDoesNotNameTheSeriesNeverBecomesTheMain() throws {
        let pick = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [asset(0, ownSeries: nil, userPick: true), asset(1), asset(2, representsBurst: true)]))
        XCTAssertEqual(pick.mainLocalIdentifier, "asset-2", "the representative that names the series")
        let representative = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series, fetched: [asset(0, ownSeries: nil, representsBurst: true), asset(1), asset(2)]))
        XCTAssertEqual(representative.mainLocalIdentifier, "asset-1", "the earliest photo that names the series")
    }

    func testAPickOrRepresentativeOfAnotherSeriesNeverBecomesTheMain() throws {
        // A hidden frame that names another series is kept as a member, like one with a nil identifier.
        let pick = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [asset(0, ownSeries: "OTHER", userPick: true), asset(1), asset(2, representsBurst: true)]))
        XCTAssertEqual(pick.mainLocalIdentifier, "asset-2", "the representative that names the series")
        XCTAssertEqual(pick.members.map(\.localIdentifier), ["asset-0", "asset-1"])
        let representative = try XCTUnwrap(
            PhotoBurstUploadPlanner.plan(
                forSeries: series,
                fetched: [asset(0, ownSeries: "OTHER", representsBurst: true), asset(1), asset(2)]))
        XCTAssertEqual(representative.mainLocalIdentifier, "asset-1", "the earliest photo that names the series")
        XCTAssertEqual(representative.members.map(\.localIdentifier), ["asset-0", "asset-2"])
    }

    func testASeriesWithoutAPhotoThatNamesItIsNoSeries() {
        XCTAssertNil(
            PhotoBurstUploadPlanner.plan(
                forSeries: series, fetched: [asset(1, ownSeries: nil), asset(2, ownSeries: "OTHER")]),
            "every photo stays plain or is planned in its own series")
    }
}
