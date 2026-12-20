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
        if case .keep(let member) = ExactDuplicateKeepSuggestion.decide(
            in: members, detailsOf: { sets[$0] }, storedDetailsOf: { _ in [] })
        {
            return member
        }
        return nil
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
        let oneDetail: [PhotoUID: Set<CopyDetail>] = [a: [.date(date)], b: [], c: []]
        XCTAssertEqual(suggest([a, b, c], oneDetail), a, "one detail only still wins when the others have none")
    }

    func testNoWinnerWhenEachCopyLacksADetailThatAnotherHas() {
        let sets: [PhotoUID: Set<CopyDetail>] = [
            a: [.place(latitude: 47, longitude: 15)],
            b: [.camera("Camera")],
        ]
        XCTAssertNil(suggest([a, b], sets), "each copy lacks a detail that the other has")
        XCTAssertEqual(
            ExactDuplicateKeepSuggestion.decide(in: [a, b], detailsOf: { sets[$0] }, storedDetailsOf: { _ in [] }),
            .noSuggestion(.noCopyHasEveryDetail))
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
            ExactDuplicateKeepSuggestion.decide(in: [a, b, c], detailsOf: { sets[$0] }, storedDetailsOf: { _ in [] }),
            .noSuggestion(.copiesHaveTheSameDetails))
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
        let result = ExactDuplicateKeepSuggestion.decide(
            in: [a, b], detailsOf: { $0 == b ? nil : [.camera("Camera"), .date(date)] }, storedDetailsOf: { _ in [] })
        XCTAssertEqual(result, .noSuggestion(.detailsUnknown), "unknown details fail closed")
        let known = ExactDuplicateFingerprint(captureTime: date)
        XCTAssertNil(ExactDuplicateKeepSuggestion.details(of: known, isLivePhoto: nil, tags: []), "Live state unknown")
        XCTAssertNil(ExactDuplicateKeepSuggestion.details(of: known, isLivePhoto: false, tags: nil), "tags unknown")
        XCTAssertNil(ExactDuplicateKeepSuggestion.details(of: nil, isLivePhoto: false, tags: []), "metadata unknown")
        XCTAssertNil(
            ExactDuplicateKeepSuggestion.details(of: .matchingOnly(a), isLivePhoto: false, tags: []),
            "a copy whose metadata match only its node has no details to compare")
        XCTAssertEqual(
            ExactDuplicateKeepSuggestion.details(of: known, isLivePhoto: true, tags: [PhotoTag.favorites.rawValue]),
            [.date(date), .livePhoto], "the favorite tag is no detail")
        XCTAssertEqual(
            ExactDuplicateKeepSuggestion.decide(
                in: [a, b], detailsOf: { $0 == b ? nil : [] }, storedDetailsOf: { _ in [] }),
            .noSuggestion(.detailsUnknown))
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

    // MARK: - The review group

    /// A copy in the library with `tags`, and a Live Photo when `live`.
    private func item(_ uid: PhotoUID, live: Bool = false, tags: Set<PhotoTag> = []) -> PhotoItem {
        PhotoItem(uid: uid, captureTime: date, mediaType: "image/heic", isLivePhoto: live, tags: tags)
    }

    func testTheGroupDecisionCountsLiveStateAndTagsAndNeedsEveryCopyInTheLibrary() {
        let full = ExactDuplicateFingerprint(captureTime: date, device: "Camera")
        let fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [a: full, b: full]
        let group = ExactDuplicateReviewGroup(id: "g", members: [a, b], differences: [.livePhoto])
        let stored: [PhotoUID: Set<StoredDetail>] = [a: [], b: []]
        let decide = { (items: [PhotoUID: PhotoItem]) in
            group.keepDecision(by: fingerprints, storedDetails: stored, item: { items[$0] })
        }
        XCTAssertEqual(decide([a: item(a), b: item(b)]), .noSuggestion(.copiesHaveTheSameDetails))
        XCTAssertEqual(decide([a: item(a, live: true), b: item(b)]), .keep(a), "the Live Photo is a detail")
        XCTAssertEqual(
            decide([a: item(a, live: true)]), .noSuggestion(.detailsUnknown), "the library does not show b yet")
        // A category tag is a detail; the favorite tag is none, because the merge carries it over.
        XCTAssertEqual(
            decide([a: item(a, live: true), b: item(b, tags: [.portraits])]), .noSuggestion(.noCopyHasEveryDetail),
            "the other copy has a tag that the kept copy lacks")
        XCTAssertEqual(
            decide([a: item(a, live: true, tags: [.portraits]), b: item(b)]), .keep(a), "the kept copy has the tag")
        XCTAssertEqual(
            decide([a: item(a, live: true, tags: [.portraits]), b: item(b, tags: [.portraits])]), .keep(a),
            "equal tags")
        XCTAssertEqual(
            decide([a: item(a, live: true), b: item(b, tags: [.favorites])]), .keep(a), "a favorite moves along")
    }

    func testAStoredFieldOfAnotherCopyVetoesTheSuggestionAndNeverDecidesOne() {
        let place = ExactDuplicateFingerprint(captureTime: date, latitude: 47, longitude: 15, device: "Camera")
        let plain = ExactDuplicateFingerprint(captureTime: date, device: "Camera")
        let fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [a: place, b: plain]
        let orientation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        let turned = StoredDetail(section: "Camera", field: "Orientation", value: Data("[1]".utf8))
        let iCloud = StoredDetail(section: "iOS.photos", field: "ICloudID", value: Data(#"["id"]"#.utf8))
        let group = ExactDuplicateReviewGroup(id: "g", members: [a, b], differences: [.place])
        let items = [a: item(a), b: item(b)]
        let decide = { (stored: [PhotoUID: Set<StoredDetail>]) in
            group.keepDecision(by: fingerprints, storedDetails: stored, item: { items[$0] })
        }

        XCTAssertEqual(decide([:]), .noSuggestion(.detailsUnknown))
        XCTAssertEqual(
            decide([a: [orientation, iCloud], b: [orientation]]), .keep(a), "the kept copy holds each field")
        XCTAssertEqual(
            decide([a: [orientation], b: [orientation, iCloud]]), .noSuggestion(.noCopyHasEveryDetail),
            "the plain copy holds a field that the copy with the place lacks")
        XCTAssertEqual(
            decide([a: [orientation], b: [turned]]), .noSuggestion(.noCopyHasEveryDetail),
            "the same field with another value is another detail")
    }

    /// Two copies with the same visible details are a tie, whatever stored fields they hold: the stored fields never
    /// make one of them the copy to keep, so no group gets a suggestion that the list cannot explain.
    func testAStoredFieldNeverBreaksATieOfTheVisibleDetails() {
        let full = ExactDuplicateFingerprint(captureTime: date, device: "Camera")
        let fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [
            a: full, b: full, c: ExactDuplicateFingerprint(captureTime: date),
        ]
        let iCloud = StoredDetail(section: "iOS.photos", field: "ICloudID", value: Data(#"["id"]"#.utf8))
        let group = ExactDuplicateReviewGroup(id: "g", members: [a, b, c], differences: [.camera])
        let items = [a: item(a), b: item(b), c: item(c)]

        let decision = group.keepDecision(
            by: fingerprints, storedDetails: [a: [iCloud], b: [], c: []], item: { items[$0] })

        XCTAssertEqual(decision, .noSuggestion(.copiesHaveTheSameDetails))
    }

    func testAGroupWithACopyThatMatchesOnlyItsNodeHasUnknownDetails() {
        let fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [
            a: ExactDuplicateFingerprint(device: "Camera"),
            b: .matchingOnly(b),
        ]
        let group = ExactDuplicateReviewGroup(id: "g", members: [a, b], differences: [.camera])
        XCTAssertEqual(
            group.keepDecision(by: fingerprints, storedDetails: [a: [], b: [], c: []], item: { self.item($0) }),
            .noSuggestion(.detailsUnknown),
            "a copy without comparable details gives no suggestion")
    }
}
