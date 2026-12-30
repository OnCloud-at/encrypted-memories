import ImageIO
import PhotosCore
import UniformTypeIdentifiers
import XCTest
import os

@testable import UploadCore

final class PossibleDuplicateTests: XCTestCase {
    private let second = Date(timeIntervalSince1970: 1_700_000_000)

    private func uid(_ node: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: node) }

    private func photo(
        _ node: String, at time: Date? = nil, type: String = "image/jpeg", exact: Double? = nil,
        relatedVideo: String? = nil, burst: [String] = [], tags: Set<PhotoTag> = []
    ) -> PhotoItem {
        PhotoItem(
            uid: uid(node), captureTime: time ?? second, mediaType: type, isLivePhoto: relatedVideo != nil,
            relatedVideoID: relatedVideo, tags: tags, burstMemberIDs: burst,
            timelineOrder: exact.map { TimelineOrderMetadata(exactCaptureTime: Date(timeIntervalSince1970: $0)) })
    }

    /// The shared details with a place, which most of these tests compare.
    private func details(
        camera: String? = "Camera", width: Int? = 4000, height: Int? = 3000, latitude: Double? = 47.0,
        longitude: Double? = 15.0, type: String = "image/jpeg", duration: Double? = nil, second: TimeInterval = 0
    ) -> ExactDuplicateFingerprint {
        .possiblePhoto(
            type: type, camera: camera, width: width, height: height, latitude: latitude, longitude: longitude,
            duration: duration, second: second)
    }

    // MARK: - Candidates from the library, before any request

    func testCandidatesShareTheCaptureSecondAndTheKind() {
        let items = [
            photo("a"), photo("b", type: "image/heic"), photo("c", at: second.addingTimeInterval(1)),
            photo("v1", type: "video/quicktime"), photo("v2", type: "video/mp4"),
            photo("alone-video", at: second.addingTimeInterval(5), type: "video/mp4"),
        ]
        XCTAssertEqual(
            PossibleDuplicateCandidates.groups(of: items, sameBytes: [], includesVideos: true),
            [[uid("a"), uid("b")], [uid("v1"), uid("v2")]])
        XCTAssertEqual(
            PossibleDuplicateCandidates.groups(of: items, sameBytes: [], includesVideos: false),
            [[uid("a"), uid("b")]], "without videos only the photos stay candidates")
    }

    func testCandidatesLeaveOutBurstsPairedVideosAndKeepKnownMomentsApart() {
        let items = [
            photo("live", relatedVideo: "paired"), photo("paired", type: "video/quicktime"),
            photo("other-video", type: "video/quicktime"),
            photo("burst1", burst: ["burst1", "burst2"]), photo("tagged", tags: [.bursts]),
            photo("early", exact: 1_700_000_000.2), photo("late", exact: 1_700_000_000.7),
            photo("unknown-moment"),
        ]
        XCTAssertEqual(
            PossibleDuplicateCandidates.groups(of: items, sameBytes: [], includesVideos: true), [],
            "two known moments keep their photos apart and leave out the photos without a moment")
        let oneMoment = [photo("a", exact: 1_700_000_000.2), photo("b"), photo("c", exact: 1_700_000_000.2)]
        XCTAssertEqual(
            PossibleDuplicateCandidates.groups(of: oneMoment, sameBytes: [], includesVideos: true),
            [[uid("a"), uid("b"), uid("c")]], "one known moment takes the photos without a moment")
        let twoMoments = [
            photo("x", exact: 1_700_000_000.1), photo("y", exact: 1_700_000_000.6), photo("z"),
            photo("w", exact: 1_700_000_000.6),
        ]
        for order in [twoMoments, twoMoments.reversed()] {
            XCTAssertEqual(
                Set(PossibleDuplicateCandidates.groups(of: order, sameBytes: [], includesVideos: true).map(Set.init)),
                [[uid("y"), uid("w")]], "the order of the photos changes nothing")
        }
    }

    func testCopiesWithTheSameBytesCountOnceAndAGroupNeedsTwoFiles() {
        let items = [
            photo("a1"), photo("a2"), photo("b"), photo("x1", at: second.addingTimeInterval(9)),
            photo("x2", at: second.addingTimeInterval(9)),
        ]
        XCTAssertEqual(
            PossibleDuplicateCandidates.groups(
                of: items, sameBytes: [[uid("a1"), uid("a2")], [uid("x1"), uid("x2")]], includesVideos: true),
            [[uid("a1"), uid("b")]],
            "the identical list already holds a2, and x1 and x2 are one file twice")
    }

    func testRunsFollowEachOtherWithinTheWindowAndEndAtTheirSizeLimit() {
        let seconds = { (node: String, offset: Double) in self.photo(node, at: self.second.addingTimeInterval(offset)) }
        let items = [
            seconds("b", 10), seconds("a", 0), seconds("later", 21), seconds("copy", 5),
            photo("v1", at: second, type: "video/mp4"),
            photo("v2", at: second.addingTimeInterval(9), type: "video/mp4"),
            photo("burst", at: second, tags: [.bursts]), seconds("new1", 100), seconds("new2", 101),
        ]
        XCTAssertEqual(
            PossibleDuplicateCandidates.runs(
                of: items, excluding: [[uid("a"), uid("copy")]], includesVideos: true),
            [[uid("new1"), uid("new2")], [uid("a"), uid("b")], [uid("v1"), uid("v2")]],
            "the newest run comes first, and eleven seconds end a run")
        let dense = (100..<160).map { photo("p\($0)") }
        XCTAssertEqual(
            PossibleDuplicateCandidates.runs(of: dense, excluding: [], includesVideos: true).map(\.count), [50, 10])
        XCTAssertEqual(
            PossibleDuplicateCandidates.runs(of: Array(dense.prefix(51)), excluding: [], includesVideos: true),
            [dense.prefix(50).map(\.uid)], "a lone photo after the cut stays out")
    }

    // MARK: - The decision after the reads

    func testPhotosOfTheSameMomentNeedAShortTimeAndDistanceTheCameraAndAPlace() {
        let policy = PossibleDuplicatePolicy(rule: .sameMoment, includesVideos: true)
        func isPair(_ first: ExactDuplicateFingerprint, _ other: ExactDuplicateFingerprint) -> Bool {
            !policy.groups(of: [[uid("a"), uid("b")]], fingerprints: [uid("a"): first, uid("b"): other]).isEmpty
        }
        XCTAssertTrue(isPair(details(), details(second: 10)))
        XCTAssertFalse(isPair(details(), details(second: 11)))
        XCTAssertTrue(isPair(details(), details(latitude: 47.0017)), "189 m")
        XCTAssertFalse(isPair(details(), details(latitude: 47.0019)), "212 m")
        XCTAssertTrue(isPair(details(), details(longitude: 15.0025)), "a degree of longitude is shorter here")
        XCTAssertTrue(isPair(details(longitude: 179.9999), details(longitude: -179.9999)))
        XCTAssertFalse(isPair(details(), details(camera: "Other")))
        XCTAssertFalse(isPair(details(), details(width: 3000)))
        XCTAssertFalse(isPair(details(latitude: nil), details(latitude: nil)), "an unknown place is never near")
    }

    func testTheStrictRuleNeedsTheSameCameraAndDimensionsInEitherOrientation() {
        let policy = PossibleDuplicatePolicy(rule: .strict, includesVideos: true)
        let fingerprints = [
            uid("a"): details(type: "image/heic"), uid("b"): details(width: 3000, height: 4000),
            uid("small"): details(width: 2000, height: 1500), uid("other-camera"): details(camera: "Other"),
        ]
        XCTAssertEqual(
            policy.groups(of: [[uid("a"), uid("b"), uid("small"), uid("other-camera")]], fingerprints: fingerprints),
            [PossibleDuplicateGroup(members: [uid("a"), uid("b")], differences: [.dimensions, .fileType])])
    }

    func testTheShapeRuleTakesASmallerCopyWithinOnePercentAndAMissingPlace() {
        let policy = PossibleDuplicatePolicy(rule: .sameShape, includesVideos: true)
        let damaged = details(width: .max, height: .max)
        XCTAssertEqual(
            policy.groups(of: [[uid("a"), uid("b")]], fingerprints: [uid("a"): damaged, uid("b"): details()]), [])
        let fingerprints = [
            uid("a"): details(), uid("small"): details(width: 2000, height: 1500, latitude: nil, longitude: nil),
            uid("nearly"): details(width: 4000, height: 3029), uid("cropped"): details(width: 4000, height: 3100),
            uid("elsewhere"): details(latitude: 48.0),
        ]
        XCTAssertEqual(
            policy.groups(
                of: [[uid("a"), uid("small"), uid("nearly"), uid("cropped"), uid("elsewhere")]],
                fingerprints: fingerprints),
            [
                PossibleDuplicateGroup(
                    members: [uid("a"), uid("small"), uid("nearly")], differences: [.place, .dimensions])
            ],
            "a ratio 0.96 % off still counts; 3.2 % off and another place do not")
    }

    func testTheSecondRuleNeedsOnlyAKnownCamera() {
        let policy = PossibleDuplicatePolicy(rule: .sameSecond, includesVideos: true)
        let fingerprints = [
            uid("a"): details(), uid("b"): details(camera: "Other", width: 100, height: 900, latitude: 1),
            uid("no-camera"): details(camera: nil),
        ]
        XCTAssertEqual(
            policy.groups(of: [[uid("a"), uid("b"), uid("no-camera")]], fingerprints: fingerprints),
            [PossibleDuplicateGroup(members: [uid("a"), uid("b")], differences: [.place, .camera, .dimensions])])
    }

    func testEveryRuleLeavesOutUnknownDetailsAndCopiesWithoutPhotoDetails() {
        for rule in PossibleDuplicateRule.allCases {
            let policy = PossibleDuplicatePolicy(rule: rule, includesVideos: true)
            let fingerprints = [
                uid("a"): details(),
                uid("no-time"): ExactDuplicateFingerprint(
                    device: "Camera", pixelWidth: 4000, pixelHeight: 3000, mimeType: "image/jpeg"),
                uid("no-type"): details(type: ""),
                uid("plain"): .matchingOnly(uid("plain")), uid("b"): details(type: "image/png"),
            ]
            XCTAssertEqual(
                policy.groups(
                    of: [[uid("unread"), uid("a"), uid("no-time"), uid("no-type"), uid("plain"), uid("b")]],
                    fingerprints: fingerprints),
                [PossibleDuplicateGroup(members: [uid("a"), uid("b")], differences: [.fileType])], "\(rule)")
        }
    }

    func testVideosNeedTheSameLengthWithinHalfASecond() {
        let video = { (duration: Double?) in self.details(type: "video/quicktime", duration: duration) }
        let fingerprints = [
            uid("a"): video(10.0), uid("b"): video(10.4), uid("long"): video(11.0), uid("no-length"): video(nil),
        ]
        let candidates = [[uid("a"), uid("b"), uid("long"), uid("no-length")]]
        XCTAssertEqual(
            PossibleDuplicatePolicy(rule: .sameShape, includesVideos: true).groups(
                of: candidates, fingerprints: fingerprints),
            [PossibleDuplicateGroup(members: [uid("a"), uid("b")], differences: [.duration])])
        XCTAssertEqual(
            PossibleDuplicatePolicy(rule: .sameShape, includesVideos: false).groups(
                of: candidates, fingerprints: fingerprints), [])
    }

    func testTheBoundariesOfTheShapeLengthAndMomentCount() {
        let shape = PossibleDuplicatePolicy(rule: .sameShape, includesVideos: true)
        let square = [uid("a"): details(width: 100, height: 100)]
        XCTAssertEqual(
            shape.groups(
                of: [[uid("a"), uid("b")]],
                fingerprints: square.merging([uid("b"): details(width: 101, height: 100)]) { $1 }
            )
            .count, 1, "a ratio exactly 1 % off counts")
        XCTAssertEqual(
            shape.groups(
                of: [[uid("a"), uid("b")]],
                fingerprints: square.merging([uid("b"): details(width: 102, height: 100)]) { $1 }),
            [], "2 % off does not")
        let video = { (duration: Double) in self.details(type: "video/mp4", duration: duration) }
        XCTAssertEqual(
            shape.groups(of: [[uid("a"), uid("b")]], fingerprints: [uid("a"): video(10), uid("b"): video(10.5)]).count,
            1,
            "a length exactly half a second off counts")
        XCTAssertEqual(
            shape.groups(of: [[uid("a"), uid("b")]], fingerprints: [uid("a"): video(10), uid("b"): video(10.51)]), [],
            "more than half a second does not")
        let sameMillisecond = [photo("p", exact: 1_700_000_000.2001), photo("q", exact: 1_700_000_000.2004)]
        XCTAssertEqual(
            PossibleDuplicateCandidates.groups(of: sameMillisecond, sameBytes: [], includesVideos: true),
            [[uid("p"), uid("q")]], "moments within the same millisecond are one moment")
        let nextMillisecond = [
            photo("p", exact: 1_700_000_000.2004), photo("q", exact: 1_700_000_000.2006),
            photo("r", exact: 1_700_000_000.2006),
        ]
        XCTAssertEqual(
            PossibleDuplicateCandidates.groups(of: nextMillisecond, sameBytes: [], includesVideos: true),
            [[uid("q"), uid("r")]], "the next millisecond is another moment")
    }

    func testAPhotoAndAVideoOfTheSameSecondAreNoPair() {
        let policy = PossibleDuplicatePolicy(rule: .sameSecond, includesVideos: true)
        let fingerprints = [uid("a"): details(), uid("v"): details(type: "video/mp4", duration: 3)]
        XCTAssertEqual(policy.groups(of: [[uid("a"), uid("v")]], fingerprints: fingerprints), [])
    }

    func testTheGroupComparesEachCopyWithItsFirstCopyAndKeepsTheRestApart() async {
        let policy = PossibleDuplicatePolicy(rule: .strict, includesVideos: true)
        let fingerprints = [
            uid("a"): details(), uid("x"): details(camera: "Other"), uid("b"): details(type: "image/heic"),
            uid("y"): details(camera: "Other", type: "image/png"),
        ]
        XCTAssertEqual(
            policy.groups(of: [[uid("a"), uid("x"), uid("b"), uid("y")]], fingerprints: fingerprints),
            [
                PossibleDuplicateGroup(members: [uid("a"), uid("b")], differences: [.fileType]),
                PossibleDuplicateGroup(members: [uid("x"), uid("y")], differences: [.fileType]),
            ])
        let dense = (0..<300).map { uid(String($0)) }
        let metadata = Dictionary(uniqueKeysWithValues: dense.map { ($0, details()) })
        var checks = 0
        let interrupted = policy.comparedGroups(of: [dense], fingerprints: metadata, pictures: nil) {
            checks += 1
            return checks == 1
        }
        XCTAssertNil(interrupted)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(policy.groups(of: [dense], fingerprints: metadata).map(\.members), [dense])
        let keys = fingerprints.keys.sorted { $0.nodeID < $1.nodeID }
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return policy.groups(of: [keys], fingerprints: fingerprints)
        }.value
        XCTAssertTrue(cancelled.isEmpty, "A cancelled comparison must never publish a partial group")
    }

    // MARK: - The same picture

    /// The thumbnail of a photo as the check reads it: saved as JPEG at `width` and `quality`, then decoded small.
    private func picture(
        dark: [CGRect], width: Int = 512, quality: Double = 0.8, light: CGFloat = 0.7
    ) throws -> PictureSignature {
        let scale = CGFloat(width) / 512
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: width * 3 / 4, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: light, green: light, blue: light * 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: width))
        context.setFillColor(CGColor(red: light * 0.3, green: light * 0.2, blue: light * 0.1, alpha: 1))
        for rect in dark { context.fill(rect.applying(CGAffineTransform(scaleX: scale, y: scale))) }
        let data = NSMutableData()
        let file = try XCTUnwrap(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(
            file, try XCTUnwrap(context.makeImage()),
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data, nil))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: PictureSignature.decodePixels,
        ]
        return try XCTUnwrap(
            PictureSignature(try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))))
    }

    private let house = [CGRect(x: 60, y: 40, width: 150, height: 200), CGRect(x: 330, y: 20, width: 60, height: 90)]
    private let tree = [CGRect(x: 300, y: 60, width: 170, height: 260)]

    func testASmallerPoorerOrLighterCopyShowsTheSamePictureAndAnotherSceneDoesNot() throws {
        let original = try picture(dark: house)
        XCTAssertTrue(original.isSamePicture(as: try picture(dark: house, width: 240, quality: 0.3)))
        XCTAssertTrue(original.isSamePicture(as: try picture(dark: house, light: 0.85)))
        XCTAssertFalse(original.isSamePicture(as: try picture(dark: tree)))
    }

    /// A stopped clock gives photos of several scenes one second. Each scene keeps its own copies, a single scene and a
    /// photo without a picture leave the list, and videos stay as they are.
    func testPhotosOfOneSecondSplitByTheirPictures() async throws {
        let pictures = [
            uid("house"): try picture(dark: house), uid("tree"): try picture(dark: tree),
            uid("small house"): try picture(dark: house, width: 240, quality: 0.3),
            uid("small tree"): try picture(dark: tree, width: 240, quality: 0.3),
            uid("field"): try picture(dark: [CGRect(x: 0, y: 0, width: 512, height: 120)]),
        ]
        let photos = ["house", "tree", "small house", "field", "no thumbnail", "small tree"].map(uid)
        let videos = ["video 1", "video 2"].map(uid)
        var fingerprints = Dictionary(uniqueKeysWithValues: photos.map { ($0, details()) })
        for video in videos { fingerprints[video] = details(type: "video/mp4", duration: 3) }
        let policy = PossibleDuplicatePolicy.standard
        let listed = policy.groups(of: [photos, videos], fingerprints: fingerprints)
        XCTAssertEqual(listed.map(\.members), [photos, videos], "the details alone list every photo of the second")

        let groups = await policy.groupsOfSamePictures(
            in: PossibleDuplicateScan(groups: listed, fingerprints: fingerprints)
        ) { pictures[$0] }

        XCTAssertEqual(
            groups.map(\.members), [[uid("house"), uid("small house")], [uid("tree"), uid("small tree")], videos])
    }

    /// The device gets hot with the first picture. The check reads the second one after the device cooled down.
    func testThePictureCheckWaitsWhileTheDeviceIsHot() async throws {
        let runtime = LibraryRuntimeState.makeProcessState()
        let same = try picture(dark: house)
        let photos = [uid("a"), uid("b")]
        let fingerprints = Dictionary(uniqueKeysWithValues: photos.map { ($0, details()) })
        let scan = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: photos, differences: [])], fingerprints: fingerprints)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let check = Task {
            await PossibleDuplicatePolicy.standard.groupsOfSamePictures(in: scan, runtime: runtime) { _ in
                reads.withLock { count in
                    if count == 0 { runtime.update { $0.thermalLevel = .serious } }
                    count += 1
                }
                return same
            }
        }
        let started = await pollUntil { reads.withLock { $0 } > 0 }
        XCTAssertTrue(started)
        let readsOnHotDevice = await pollUntil(timeout: .milliseconds(100)) { reads.withLock { $0 } > 1 }
        XCTAssertFalse(readsOnHotDevice, "the second picture waits")

        runtime.update { $0.thermalLevel = .nominal }

        let groups = await check.value
        XCTAssertEqual(groups.map(\.members), [photos])
    }
}
