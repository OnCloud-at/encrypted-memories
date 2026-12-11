import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

final class ExactDuplicateKeepSuggestionTests: XCTestCase {
    private let a = PhotoUID(volumeID: "v", nodeID: "a")
    private let b = PhotoUID(volumeID: "v", nodeID: "b")
    private let c = PhotoUID(volumeID: "v", nodeID: "c")
    private let d = PhotoUID(volumeID: "v", nodeID: "d")
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func suggest(
        _ members: [PhotoUID], _ sets: [PhotoUID: Set<CopyDetail>]
    ) -> PhotoUID? {
        ExactDuplicateKeepSuggestion.mostDetailed(in: members) { sets[$0] }
    }

    // MARK: - The rule

    func testACopyWithEveryDetailOfTheOthersWins() {
        let full: Set<CopyDetail> = [.camera("Camera"), .place(latitude: 47, longitude: 15)]
        let sets: [PhotoUID: Set<CopyDetail>] = [a: full, b: [.camera("Camera")], c: []]
        XCTAssertEqual(suggest([a, b, c], sets), a, "the copy with every detail of the others wins")
        XCTAssertEqual(suggest([c, b, a], sets), a, "the order of the members changes nothing")
        // b lacks the place that a has, and c lacks the camera that a has.
        let partial: [PhotoUID: Set<CopyDetail>] = [
            a: full, b: [.camera("Camera")], c: [.place(latitude: 47, longitude: 15)],
        ]
        XCTAssertEqual(suggest([a, b, c], partial), a)
    }

    func testNoWinnerWhenEachCopyLacksADetailThatAnotherHas() {
        let sets: [PhotoUID: Set<CopyDetail>] = [
            a: [.place(latitude: 47, longitude: 15)],
            b: [.camera("Camera")],
        ]
        XCTAssertNil(suggest([a, b], sets), "each copy lacks a detail that the other has")
        XCTAssertEqual(
            ExactDuplicateKeepSuggestion.decide(in: [a, b]) { sets[$0] }, .noSuggestion(.noCopyHasEveryDetail))
        // Different values of one field count as details that the other copy lacks.
        let differentPlaces: [PhotoUID: Set<CopyDetail>] = [
            a: [.place(latitude: 47, longitude: 15)],
            b: [.place(latitude: 48, longitude: 16), .camera("Camera")],
        ]
        XCTAssertNil(suggest([a, b], differentPlaces))
    }

    func testATieWithTheFullSetOfDetailsHasNoSuggestion() {
        let full: Set<CopyDetail> = [.date(date), .camera("Camera")]
        let sets: [PhotoUID: Set<CopyDetail>] = [a: full, b: full, c: [.date(date)]]
        XCTAssertNil(suggest([a, b, c], sets), "two copies tie with every detail")
        XCTAssertEqual(
            ExactDuplicateKeepSuggestion.decide(in: [a, b, c]) { sets[$0] }, .noSuggestion(.copiesHaveTheSameDetails))
    }

    func testOneDetailOnlyDecidesWhenOnlyOneCopyHasIt() {
        let sets: [PhotoUID: Set<CopyDetail>] = [a: [.date(date)], b: [], c: []]
        XCTAssertEqual(suggest([a, b, c], sets), a, "one detail only still wins when the others have none")
    }

    func testThreeOrMoreCopiesNeedOneUniqueSuperset() {
        let sets: [PhotoUID: Set<CopyDetail>] = [
            a: [.camera("Camera")],
            b: [.camera("Camera"), .dimensions(width: 4000, height: 3000)],
            c: [.camera("Camera"), .dimensions(width: 4000, height: 3000), .fileType("image/jpeg")],
            d: [.camera("Camera")],
        ]
        XCTAssertEqual(suggest([a, b, c, d], sets), c)
        let tied: [PhotoUID: Set<CopyDetail>] = [
            a: [.camera("Camera"), .fileType("image/jpeg")],
            b: [.camera("Camera"), .fileType("image/jpeg")],
            c: [.camera("Camera")],
        ]
        XCTAssertNil(suggest([a, b, c], tied), "two of three tie with the full set")
    }

    func testNoSuggestionWithoutDetailsForOneCopyOrWithACopyWhoseDetailsAreUnknown() {
        XCTAssertNil(suggest([a, b], [a: [], b: []]), "copies without details tie")
        XCTAssertNil(suggest([a], [a: [.date(date)]]), "one copy has nothing to move")
        let result = ExactDuplicateKeepSuggestion.mostDetailed(in: [a, b]) { member in
            member == b ? nil : [.camera("Camera"), .date(date)]
        }
        XCTAssertNil(result, "unknown details fail closed")
        XCTAssertEqual(
            ExactDuplicateKeepSuggestion.decide(in: [a, b]) { $0 == b ? nil : [] }, .noSuggestion(.detailsUnknown))
    }

    // MARK: - The fingerprint mapping

    func testTheFingerprintMapsEveryKnownFieldToADetail() {
        let fingerprint = ExactDuplicateFingerprint(
            captureTime: date, latitude: 47, longitude: 15, device: "Camera", pixelWidth: 4000, pixelHeight: 3000,
            durationSeconds: 3, mimeType: "video/quicktime")
        XCTAssertEqual(
            fingerprint.copyDetails,
            [
                .date(date), .place(latitude: 47, longitude: 15), .camera("Camera"),
                .dimensions(width: 4000, height: 3000), .duration(3), .fileType("video/quicktime"),
            ])
    }

    func testAMissingValueIsNoDetailAndAHalfKnownPlaceDoesNotLoseToAnotherPlace() {
        XCTAssertEqual(ExactDuplicateFingerprint().copyDetails, [], "no known field, no detail")
        XCTAssertEqual(
            ExactDuplicateFingerprint(device: "", mimeType: "").copyDetails, [], "an empty camera or type is no detail")
        let half = ExactDuplicateFingerprint(latitude: 47, pixelWidth: 4000).copyDetails
        XCTAssertEqual(half, [.place(latitude: 47, longitude: nil), .dimensions(width: 4000, height: nil)])
        let full = ExactDuplicateFingerprint(latitude: 48, longitude: 15, pixelWidth: 4000, pixelHeight: 3000)
        XCTAssertNil(
            suggest([a, b], [a: half, b: full.copyDetails]),
            "the full place does not carry the other latitude, so neither copy carries every detail")
    }

    func testACopyCarriesEveryDetailOnlyWhenItsDetailsContainTheOtherOnes() {
        let full = ExactDuplicateFingerprint(captureTime: date, latitude: 47, longitude: 15, device: "Camera")
        let fewer = ExactDuplicateFingerprint(captureTime: date, device: "Camera")
        let otherPlace = ExactDuplicateFingerprint(captureTime: date, latitude: 48, longitude: 15)
        XCTAssertTrue(full.carriesEveryDetail(of: fewer))
        XCTAssertTrue(full.carriesEveryDetail(of: full), "equal copies carry each other's details")
        XCTAssertFalse(fewer.carriesEveryDetail(of: full), "the place is missing")
        XCTAssertFalse(full.carriesEveryDetail(of: otherPlace), "another place is a detail that the copy lacks")
        XCTAssertFalse(
            full.carriesEveryDetail(of: .matchingOnly(a)), "a copy without comparable details is never covered")
        XCTAssertFalse(ExactDuplicateFingerprint.matchingOnly(a).carriesEveryDetail(of: ExactDuplicateFingerprint()))
    }

    // MARK: - The review group

    func testTheGroupSuggestionCountsLivePhotoAsADetailAndNeedsEveryCopyInTheLibrary() {
        let full = ExactDuplicateFingerprint(captureTime: date, device: "Camera")
        let fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [a: full, b: full]
        let group = ExactDuplicateReviewGroup(id: "g", members: [a, b], differences: [.livePhoto])
        XCTAssertNil(group.keepSuggestion(by: fingerprints, livePhoto: { _ in false }), "equal details tie")
        XCTAssertEqual(
            group.keepSuggestion(by: fingerprints, livePhoto: { $0 == a }), a,
            "the Live Photo carries a detail that the other copy lacks")
        XCTAssertNil(
            group.keepSuggestion(by: fingerprints, livePhoto: { $0 == a ? true : nil }),
            "the library does not show b, so its Live Photo state is unknown")
    }

    func testTheGroupSuggestionIgnoresACopyThatMatchesOnlyItsNode() {
        let fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [
            a: ExactDuplicateFingerprint(device: "Camera"),
            b: .matchingOnly(b),
        ]
        let group = ExactDuplicateReviewGroup(id: "g", members: [a, b], differences: [.camera])
        XCTAssertNil(
            group.keepSuggestion(by: fingerprints, livePhoto: { _ in false }),
            "a copy without comparable details gives no suggestion")
    }
}
