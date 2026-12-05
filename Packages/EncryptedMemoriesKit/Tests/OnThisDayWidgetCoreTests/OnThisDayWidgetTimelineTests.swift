import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import KeychainTestSupport
import OnThisDayWidgetWriter
import Testing
import WidgetKit

@testable import OnThisDayWidgetCore
@testable import PhotosCore

@Suite struct OnThisDayWidgetTimelineTests {
    private let midnight = Date(timeIntervalSince1970: 1_795_910_400)
    private let photos = OnThisDayWidgetContent.photos([
        OnThisDayWidgetPhoto(yearsAgo: 1, jpeg: Data([1])), OnThisDayWidgetPhoto(yearsAgo: 4, jpeg: Data([4])),
    ])

    /// The photos rotate hourly; at midnight the same photos continue as the photos of an earlier day, which show
    /// their capture date, and the widget asks again an hour later.
    @Test func photosRotateHourlyAndMidnightKeepsThemAsAnEarlierDay() throws {
        let now = midnight.addingTimeInterval(-3 * 3_600 - 600)
        let entries = OnThisDayWidgetTimeline.entries(content: photos, validUntil: midnight, now: now)
        #expect(entries.map(\.date) == [0, 1, 2, 3].map { now.addingTimeInterval(Double($0) * 3_600) } + [midnight])
        let indices = entries.compactMap(\.photoIndex)
        #expect(indices.count == 5)
        for (earlier, later) in zip(indices, indices.dropFirst()) { #expect(later == (earlier + 1) % 2) }
        let last = try #require(entries.last)
        guard case .photos(let today) = photos else { return }
        #expect(last.content == .otherDayPhotos(today))
        #expect(
            OnThisDayWidgetTimeline.nextReload(content: photos, validUntil: midnight, now: now)
                == midnight.addingTimeInterval(3_600))
    }

    @Test func entriesStayAtLeastFiveMinutesApartBeforeMidnight() {
        let now = midnight.addingTimeInterval(-3_600 - 120)
        let entries = OnThisDayWidgetTimeline.entries(content: photos, validUntil: midnight, now: now)
        // The second hourly entry would come two minutes before midnight, so midnight follows the first one.
        #expect(entries.map(\.date) == [now, midnight])
    }

    /// a stale day shows no photo.
    @Test func aStaleDayShowsNoPhoto() {
        let entries = OnThisDayWidgetTimeline.entries(content: photos, validUntil: midnight, now: midnight)
        #expect(entries == [OnThisDayWidgetTimeline.Entry(date: midnight, content: .openApp)])
        let unknown = OnThisDayWidgetTimeline.entries(content: photos, validUntil: nil, now: midnight)
        #expect(unknown == [OnThisDayWidgetTimeline.Entry(date: midnight, content: .openApp)])
    }

    @Test func aDayWithoutMemoriesEndsAtMidnightAndOffStaysOff() {
        let now = midnight.addingTimeInterval(-60)
        #expect(
            OnThisDayWidgetTimeline.entries(content: .noMemories, validUntil: midnight, now: now) == [
                .init(date: now, content: .noMemories), .init(date: midnight, content: .openApp),
            ])
        #expect(
            OnThisDayWidgetTimeline.entries(content: .noEarlierPhotos, validUntil: midnight, now: now) == [
                .init(date: now, content: .noEarlierPhotos), .init(date: midnight, content: .openApp),
            ])
        #expect(
            OnThisDayWidgetTimeline.entries(content: .off, validUntil: midnight, now: now) == [
                .init(date: now, content: .off)
            ])
    }

    /// Lock Screen families never get a photo, only its number of years.
    @Test func lockScreenFamiliesNeverDrawAPhoto() {
        let photo = OnThisDayWidgetPhoto(yearsAgo: 4, jpeg: Data([4]))
        #expect(OnThisDayWidgetPresentation(content: photos, photoIndex: 1, surface: .lockScreen) == .years(4))
        #expect(OnThisDayWidgetPresentation(content: photos, photoIndex: 1, surface: .homeScreen) == .photo(photo))
        for content in [OnThisDayWidgetContent.off, .openApp, .noMemories, .noEarlierPhotos] {
            for surface in [OnThisDayWidgetPresentation.Surface.lockScreen, .homeScreen] {
                #expect(
                    OnThisDayWidgetPresentation(content: content, photoIndex: nil, surface: surface)
                        == .message(content))
            }
        }
        #expect(OnThisDayWidgetPresentation(content: photos, photoIndex: 5, surface: .homeScreen) == .message(photos))
    }

    /// Every Home Screen family draws a photo; every accessory family, and every family this code does not know,
    /// never does and reads no photo file.
    @Test func onlyTheHomeScreenFamiliesDrawAPhoto() {
        for family in [WidgetFamily.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge] {
            #expect(OnThisDayWidgetPresentation.Surface(family: family) == .homeScreen)
            #expect(OnThisDayWidgetPresentation.Surface(family: family).drawsPhotos)
        }
        #if os(iOS)
            for family in [WidgetFamily.accessoryCircular, .accessoryRectangular, .accessoryInline] {
                #expect(OnThisDayWidgetPresentation.Surface(family: family) == .lockScreen)
                #expect(!OnThisDayWidgetPresentation.Surface(family: family).drawsPhotos)
            }
        #endif
    }

    /// A photo whose file was not read never draws, also on the Home Screen.
    @Test func aPhotoWithoutItsFileDrawsNoPhoto() {
        let unread = OnThisDayWidgetContent.photos([OnThisDayWidgetPhoto(yearsAgo: 2, jpeg: nil)])
        #expect(OnThisDayWidgetPresentation(content: unread, photoIndex: 0, surface: .homeScreen) == .message(.openApp))
        #expect(OnThisDayWidgetPresentation(content: unread, photoIndex: 0, surface: .lockScreen) == .years(2))
    }

    /// A tap on a drawn Home Screen photo opens that photo by its token; the off state opens the privacy settings with
    /// the Widgets switch; the Lock Screen families and every other state without a drawn photo open the On This Day
    /// area, never a token link.
    @Test func onlyADrawnHomeScreenPhotoLinksToItsPhoto() {
        let linked = OnThisDayWidgetContent.photos([
            OnThisDayWidgetPhoto(yearsAgo: 1, jpeg: Data([1]), linkToken: "token-one"),
            OnThisDayWidgetPhoto(yearsAgo: 2, jpeg: nil, linkToken: "token-two"),
            OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: Data([3])),
        ])
        typealias Surface = OnThisDayWidgetPresentation.Surface
        func route(_ content: OnThisDayWidgetContent, _ index: Int?, _ surface: Surface) -> AppRoute {
            OnThisDayWidgetPresentation(content: content, photoIndex: index, surface: surface).route
        }
        #expect(route(linked, 0, .homeScreen) == .onThisDayPhoto(token: "token-one"))
        #expect(route(linked, 0, .lockScreen) == .onThisDay)
        #expect(route(linked, 1, .homeScreen) == .onThisDay, "a photo whose file was not read is not drawn")
        #expect(route(linked, 2, .homeScreen) == .onThisDay, "a photo without a token")
        for surface in [Surface.lockScreen, .homeScreen] {
            #expect(route(.off, nil, surface) == .privacySettings, "the off state links to the Widgets switch")
            for content in [OnThisDayWidgetContent.locked, .preparing, .openApp, .noMemories, .noEarlierPhotos] {
                #expect(route(content, nil, surface) == .onThisDay)
            }
        }
    }

    /// Only a locked folder asks for a new timeline by itself, after 15 minutes, and a Keychain error after an hour;
    /// every other state waits for the app, which reloads the widget when it writes or deletes. No placeholder shows a
    /// photo.
    @Test func onlyALockedFolderAsksAgainByItself() {
        let now = midnight.addingTimeInterval(-7_200)
        #expect(OnThisDayWidgetTimeline.nextReload(content: .locked, now: now) == now.addingTimeInterval(900))
        #expect(
            OnThisDayWidgetTimeline.nextReload(content: .preparing, keychainFailed: true, now: now)
                == now.addingTimeInterval(3_600))
        for content in [OnThisDayWidgetContent.off, .preparing, .openApp, .noMemories, .noEarlierPhotos, photos] {
            #expect(OnThisDayWidgetTimeline.nextReload(content: content, now: now) == nil)
        }
        for content in [OnThisDayWidgetContent.locked, .preparing] {
            #expect(
                OnThisDayWidgetTimeline.entries(content: content, validUntil: midnight, now: now) == [
                    .init(date: now, content: content)
                ])
        }
    }

    /// The widget's timeline reads the photo files for a Home Screen family and only the manifest for a Lock Screen
    /// family.
    @Test func theTimelineReadsPhotoFilesOnlyForTheHomeScreen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = MemoryKeychainStore()
        let store = OnThisDayWidgetStore(folder: OnThisDayWidgetFolder(url: root, keychain: keychain))
        let day = DateInterval(start: midnight.addingTimeInterval(-86_400), end: midnight)
        let jpeg = Data(repeating: 4, count: 1_000)
        let uid = PhotoUID(volumeID: "v", nodeID: "four")
        #expect(
            store.write(
                day: day, timeZone: .gmt, hasMemories: true, hasEarlierPhotos: true,
                photos: [OnThisDayWidgetStore.Photo(yearsAgo: 4, uid: uid, jpeg: jpeg)],
                generation: store.newWriteGeneration()))
        let reads = Recorder<String>()
        let folder = OnThisDayWidgetFolder(url: root, keychain: keychain) { url in
            reads.append(url.lastPathComponent)
            return try Data(contentsOf: url)
        }
        let now = midnight.addingTimeInterval(-3_600)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let captureDay = OnThisDayWidgetCaptureDay(storedDay: day.start, yearsAgo: 4, calendar: calendar)
        let lock = OnThisDayWidgetTimeline.timeline(
            folder: folder, surface: .lockScreen, now: now, timeZone: .gmt, calendar: calendar)
        #expect(reads.count == 1, "the manifest only")
        #expect(
            lock.entries.first?.content
                == .photos([OnThisDayWidgetPhoto(yearsAgo: 4, jpeg: nil, captureDay: captureDay)]))
        #expect(lock.nextReload == midnight.addingTimeInterval(3_600))

        let home = OnThisDayWidgetTimeline.timeline(
            folder: folder, surface: .homeScreen, now: now, timeZone: .gmt, calendar: calendar)
        #expect(reads.count == 1 + 2)
        let token = OnThisDayWidgetLink.token(for: uid, keys: try #require(try folder.storedKeys()))
        #expect(
            home.entries.first?.content
                == .photos([OnThisDayWidgetPhoto(yearsAgo: 4, jpeg: jpeg, linkToken: token, captureDay: captureDay)]))
    }

    /// The stored JPEG is new, at most 600 px on its longest side, and carries no EXIF or GPS data.
    @Test func theStoredPhotoIsReencodedWithoutMetadata() throws {
        let source = try #require(Self.jpegWithLocation(width: 1_600, height: 900))
        let sourceProperties = try #require(Self.properties(of: source))
        #expect(sourceProperties[kCGImagePropertyGPSDictionary] != nil)

        let stored = try #require(OnThisDayWidgetImage.jpeg(fromThumbnail: source))
        let properties = try #require(Self.properties(of: stored))
        Self.expectNoPrivateMetadata(properties)
        let width = try #require(properties[kCGImagePropertyPixelWidth] as? Int)
        let height = try #require(properties[kCGImagePropertyPixelHeight] as? Int)
        #expect(max(width, height) == OnThisDayWidgetLimits.maxPixelSize)
        #expect(width > height)
    }

    /// a thumbnail that is already small enough is re-encoded, too; its size stays and its metadata goes.
    @Test func aSmallThumbnailKeepsItsSizeAndLosesItsMetadata() throws {
        let source = try #require(Self.jpegWithLocation(width: 320, height: 240))
        #expect(Self.properties(of: source)?[kCGImagePropertyGPSDictionary] != nil)
        let stored = try #require(OnThisDayWidgetImage.jpeg(fromThumbnail: source))
        let properties = try #require(Self.properties(of: stored))
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 320)
        Self.expectNoPrivateMetadata(properties)
    }

    @Test func bytesThatAreNoImageStoreNothing() {
        #expect(OnThisDayWidgetImage.jpeg(fromThumbnail: Data("no image".utf8)) == nil)
    }

    // MARK: Images

    /// No GPS data, and EXIF only with what ImageIO writes for every new JPEG: its pixel size and color space.
    private static func expectNoPrivateMetadata(_ properties: [CFString: Any]) {
        #expect(properties[kCGImagePropertyGPSDictionary] == nil)
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let technical: Set<CFString> = [
            kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension, kCGImagePropertyExifColorSpace,
        ]
        #expect(Set(exif.keys).isSubset(of: technical), "unexpected EXIF keys: \(exif.keys)")
        #expect(exif[kCGImagePropertyExifUserComment] == nil)
    }

    private static func image(width: Int, height: Int) -> CGImage? {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context?.makeImage()
    }

    private static func jpegWithLocation(width: Int, height: Int) -> Data? {
        guard let image = image(width: width, height: height) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let metadata: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.2, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "private"],
        ]
        CGImageDestinationAddImage(destination, image, metadata as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func properties(of data: Data) -> [CFString: Any]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    }
}

/// The widget decodes the opened JPEG the same way on iOS and macOS.
@Suite struct OnThisDayWidgetPhotoImageTests {
    @Test func anOpenedJPEGDecodesAndAnythingElseDoesNot() throws {
        let context = try #require(
            CGContext(
                data: nil, width: 8, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 4))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))

        let image = try #require(OnThisDayWidgetPhoto(yearsAgo: 1, jpeg: data as Data).image)
        #expect(image.width == 8 && image.height == 4)
        #expect(OnThisDayWidgetPhoto(yearsAgo: 1, jpeg: Data("not a jpeg".utf8)).image == nil)
        #expect(OnThisDayWidgetPhoto(yearsAgo: 1, jpeg: nil).image == nil, "a photo whose file was not read")
    }
}
