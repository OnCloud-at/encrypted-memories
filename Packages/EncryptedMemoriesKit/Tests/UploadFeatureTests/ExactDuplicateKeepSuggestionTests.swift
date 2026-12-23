import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

final class ExactDuplicateKeepSuggestionTests: XCTestCase {
    private let a = PhotoUID(volumeID: "v", nodeID: "a")
    private let b = PhotoUID(volumeID: "v", nodeID: "b")
    private let early = Date(timeIntervalSince1970: 1_700_000_000)
    private let late = Date(timeIntervalSince1970: 1_700_003_600)

    /// One copy as the ranking read it.
    private struct Copy {
        var details = ExactDuplicateFingerprint()
        var stored: Set<StoredDetail>? = []
        var isShared = false
        var isInOwnAlbum = false
        var isFavorite = false
        var files: ExactDuplicateFileLoss? = .init()
    }

    private func decide(_ copies: [Copy]) -> KeepSuggestionDecision? {
        let members = [a, b, PhotoUID(volumeID: "v", nodeID: "c")]
        let known = Dictionary(uniqueKeysWithValues: zip(members, copies))
        return ExactDuplicateKeepSuggestion.decide(
            in: Array(members.prefix(copies.count)), fingerprintOf: { known[$0]?.details },
            storedDetailsOf: { known[$0]?.stored },
            factsOf: { member in
                let copy = known[member] ?? Copy()
                return ExactDuplicateKeepFacts(
                    isInOwnAlbum: copy.isInOwnAlbum, isFavorite: copy.isFavorite, isNamedByManifest: false,
                    captureDate: copy.details.captureTime, isShared: copy.isShared, fileLoss: copy.files)
            })
    }

    /// Each row: the second copy wins by exactly one rule, against every later rule. The first copy has the smaller ID.
    func testEachRuleOfTheRankingDecidesBeforeTheNextOne() {
        let camera = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        let turned = StoredDetail(section: "Camera", field: "Orientation", value: Data("[1]".utf8))
        let other = StoredDetail(section: "iOS.photos", field: "ICloudID", value: Data(#"["id"]"#.utf8))
        let bare = Copy(details: .init(captureTime: early))
        let full = ExactDuplicateFingerprint(captureTime: early, latitude: 47, longitude: 15, device: "Camera")
        let rows: [(rule: String, first: Copy, second: Copy, losesNothing: Bool)] = [
            ("a shared copy stays", Copy(details: full), Copy(details: bare.details, isShared: true), false),
            (
                "the copy that can have every file", Copy(details: full, isInOwnAlbum: true, files: .init(missing: 3)),
                bare, false
            ),
            ("nothing is lost", bare, Copy(details: full, files: .init(missing: 3)), true),
            (
                "the fewest kinds of detail", Copy(details: .init(captureTime: early, latitude: 47, longitude: 15)),
                Copy(details: .init(captureTime: late, device: "Camera", pixelWidth: 1, durationSeconds: 1)), false
            ),
            (
                "the date before the place", Copy(details: .init(latitude: 47, longitude: 15)),
                Copy(details: .init(captureTime: late)), false
            ),
            (
                "the place before the camera", Copy(details: .init(captureTime: early, device: "Camera")),
                Copy(details: .init(captureTime: early, latitude: 47, longitude: 15)), false
            ),
            (
                "the camera before the rest", Copy(details: .init(captureTime: early, mimeType: "image/heic")),
                Copy(details: .init(captureTime: early, device: "Camera")), false
            ),
            (
                "the details of the attached files", Copy(details: bare.details, files: .init(lesser: 2)),
                Copy(details: .init(captureTime: late), files: .init(missing: 1, lesser: 1)), false
            ),
            ("the files are there", Copy(details: full, files: .init(missing: 1)), Copy(details: full), true),
            (
                "the earliest date before a hidden field, the album, and the favorite",
                Copy(details: .init(captureTime: late), stored: [camera], isInOwnAlbum: true, isFavorite: true), bare,
                false
            ),
            (
                "the fields that the list does not show",
                Copy(details: bare.details, stored: [turned], isInOwnAlbum: true),
                Copy(details: bare.details, stored: [camera, other]), false
            ),
            ("the album", bare, Copy(details: bare.details, isInOwnAlbum: true), true),
        ]
        for (rule, first, second, losesNothing) in rows {
            XCTAssertEqual(decide([first, second]), .keep(b, losesNothing: losesNothing), rule)
        }
        XCTAssertEqual(decide([bare, bare]), .keep(a, losesNothing: true), "equal copies end at the smallest ID")
    }

    func testAGroupWithAnUnknownCopyOrWithoutACopyThatCanStayHasNoPreselection() {
        let known = Copy(details: .init(captureTime: early))
        for unknown in [
            Copy(details: .matchingOnly(b)), Copy(details: known.details, stored: nil),
            Copy(details: known.details, files: nil),
        ] {
            XCTAssertEqual(decide([known, unknown]), .noSuggestion(.detailsUnknown))
        }
        let shared = Copy(details: known.details, isShared: true)
        XCTAssertEqual(decide([shared, known, shared]), .noSuggestion(.refused(.shared)), "a trash ends one sharing")
        let inAlbum = Copy(details: known.details, isInOwnAlbum: true, files: .init(missing: 1))
        XCTAssertEqual(decide([inAlbum, inAlbum]), .noSuggestion(.refused(.albumRefusesFile)))
        let incomplete = Copy(details: known.details, isShared: true, files: .init(missing: 1))
        XCTAssertEqual(decide([known, incomplete]), .noSuggestion(.refused(.relatedFileWithoutTwin)))
        XCTAssertNil(decide([known]), "one copy has nothing to move")
        let group = ExactDuplicateReviewGroup(id: "g", members: [a, b], differences: [.camera])
        let item = PhotoItem(uid: a, captureTime: early, mediaType: "image/heic")
        XCTAssertEqual(
            group.keepDecision(
                fingerprintOf: { _ in known.details }, storedDetails: [a: [], b: []],
                factsOf: { _ in
                    .init(isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil)
                }, item: { [a] in $0 == a ? item : nil }),
            .noSuggestion(.detailsUnknown), "the library does not show the other copy yet")
    }

    func testTheFingerprintMapsEveryKnownFieldToADetail() {
        let fingerprint = ExactDuplicateFingerprint(
            captureTime: early, latitude: 47, longitude: 15, device: "Camera", pixelWidth: 4000, pixelHeight: 3000,
            durationSeconds: 3, mimeType: "video/quicktime")
        XCTAssertEqual(
            fingerprint.copyDetails,
            [
                .date(early), .place(latitude: 47, longitude: 15), .camera("Camera"),
                .dimensions(width: 4000, height: 3000), .duration(3), .fileType("video/quicktime"),
            ])
    }

    func testAMissingValueIsNoDetailAndAHalfKnownPlaceDoesNotLoseToAnotherPlace() {
        XCTAssertEqual(ExactDuplicateFingerprint().copyDetails, [], "no known field, no detail")
        XCTAssertEqual(
            ExactDuplicateFingerprint(device: "", mimeType: "").copyDetails, [], "an empty camera or type is no detail")
        let half = ExactDuplicateFingerprint(latitude: 47, pixelWidth: 4000)
        XCTAssertEqual(half.copyDetails, [.place(latitude: 47, longitude: nil), .dimensions(width: 4000, height: nil)])
        let full = ExactDuplicateFingerprint(latitude: 48, longitude: 15, pixelWidth: 4000, pixelHeight: 3000)
        XCTAssertEqual(
            decide([Copy(details: half), Copy(details: full)]), .keep(a, losesNothing: false),
            "the full place does not carry the other latitude, so neither copy carries every detail")
    }
}
