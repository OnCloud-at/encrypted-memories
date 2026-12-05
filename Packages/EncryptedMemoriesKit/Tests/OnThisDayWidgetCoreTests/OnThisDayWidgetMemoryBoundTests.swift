import CoreGraphics
import Foundation
import ImageIO
import KeychainTestSupport
import OnThisDayWidgetWriter
import Testing

@testable import OnThisDayWidgetCore
@testable import PhotosCore

/// The widget extension holds little memory: a timeline has at most six photo entries plus the entry at the end of
/// the day, and decodes each photo once, at most 600 pixels on its longest side, for all its entries.
@Suite struct OnThisDayWidgetMemoryBoundTests {
    private static let vienna = TimeZone(identifier: "Europe/Vienna")!
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = vienna
        return calendar
    }
    private static let day: DateInterval = {
        let start = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4))!
        return calendar.dateInterval(of: .day, for: start)!
    }()

    /// At any time of the day, with one to six photos, built at 18:00 too: at most six photo entries, then the entry at
    /// the end of the day, and the widget asks again at exactly `min(end of day + 1 hour, now + 6 hours)`.
    @Test func aTimelineHoldsAtMostSixPhotoEntriesAndTheEndOfTheDay() throws {
        let day = Self.day
        for count in [1, 2, 6] {
            let photos = (1...count).map { OnThisDayWidgetPhoto(yearsAgo: $0, jpeg: Data([UInt8($0)])) }
            let content = OnThisDayWidgetContent.photos(photos)
            for now in [
                day.start.addingTimeInterval(60), day.start.addingTimeInterval(12 * 3_600),
                day.end.addingTimeInterval(-6 * 3_600), day.end.addingTimeInterval(-3 * 3_600),
                day.end.addingTimeInterval(-60),
            ] {
                let entries = OnThisDayWidgetTimeline.entries(content: content, validUntil: day.end, now: now)
                let photoEntries = entries.filter { $0.content == content }
                let label = "\(count) photos at \(now.timeIntervalSince(day.start) / 3_600) h"
                #expect(!photoEntries.isEmpty, "\(label)")
                #expect(photoEntries.count <= OnThisDayWidgetTimeline.maxPhotoEntries, "\(label)")
                #expect(entries.count == photoEntries.count + 1, "\(label)")
                let last = try #require(entries.last)
                #expect(last.date == day.end && last.content == .otherDayPhotos(photos), "\(label)")
                let reload = try #require(
                    OnThisDayWidgetTimeline.nextReload(content: content, validUntil: day.end, now: now))
                // An hour after the end of the day, or six hours on, after the sixth photo entry, whichever comes first.
                // Built at 18:00 the reload falls at midnight: the next timeline shows the same photo with the same
                // capture date as the entry at the end of the day, because the turn counts whole hours.
                let expected = min(day.end.addingTimeInterval(3_600), now.addingTimeInterval(6 * 3_600))
                #expect(reload == expected, "\(label): \(reload) instead of \(expected)")
            }
        }
    }

    /// Six stored photos of 900 x 900 pixels: a Home Screen timeline decodes each once, at most 600 pixels on its
    /// longest side, about 6 x 1.44 MB in all (ImageIO can pad each row, about 8.75 MB for six), and its entries share
    /// these bitmaps; the timeline of another day decodes them once again for itself; a Lock Screen timeline decodes
    /// nothing.
    @Test func eachPhotoIsDecodedOncePerTimelineAndDownsampled() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = MemoryKeychainStore()
        let folder = OnThisDayWidgetFolder(url: root, keychain: keychain)
        let store = OnThisDayWidgetStore(folder: folder)
        let photos = try (1...6).map { years in
            OnThisDayWidgetStore.Photo(
                yearsAgo: years, uid: PhotoUID(volumeID: "v", nodeID: "photo-\(years)"),
                jpeg: try #require(Self.jpeg(side: 900, shade: Double(years) / 6)))
        }
        #expect(
            store.write(
                day: Self.day, timeZone: Self.vienna, hasMemories: true, hasEarlierPhotos: true, photos: photos,
                generation: store.newWriteGeneration()))

        let bytes = Recorder<Int>()
        let counting = OnThisDayWidgetPhotoDecoder { jpeg in
            let image = OnThisDayWidgetPhotoDecoder.downsampling.decode(jpeg)
            bytes.append(image.map { $0.bytesPerRow * $0.height } ?? 0)
            return image
        }
        func timeline(_ surface: OnThisDayWidgetPresentation.Surface, at now: Date) -> [OnThisDayWidgetTimeline.Entry] {
            OnThisDayWidgetTimeline.timeline(
                folder: folder, surface: surface, now: now, timeZone: Self.vienna, calendar: Self.calendar,
                decoder: counting
            ).entries
        }

        let today = timeline(.homeScreen, at: Self.day.start.addingTimeInterval(3_600))
        #expect(bytes.count == 6, "one decode per photo")
        let decoded = try Self.photos(in: today.first?.content).map { try #require($0.decoded) }
        #expect(decoded.count == 6)
        // Each bitmap is at most 600 x 600 pixels, so the six hold at most 6 x 600 rows of their own row length
        // (2,400 bytes for 600 pixels of 4 bytes, or a little more where the row is padded).
        #expect(decoded.allSatisfy { max($0.width, $0.height) <= OnThisDayWidgetLimits.maxPixelSize })
        #expect(bytes.values.reduce(0, +) == decoded.reduce(0) { $0 + $1.bytesPerRow * $1.height })
        for entry in today {
            let shared = try Self.photos(in: entry.content).map { try #require($0.decoded) }
            #expect(zip(shared, decoded).allSatisfy { $0 === $1 }, "every entry shares the timeline's bitmaps")
        }

        _ = timeline(.homeScreen, at: Self.day.end.addingTimeInterval(3 * 86_400))
        #expect(bytes.count == 12, "the timeline of another day decodes once for itself")
        _ = timeline(.lockScreen, at: Self.day.start.addingTimeInterval(3_600))
        #expect(bytes.count == 12, "the Lock Screen decodes nothing")
    }

    /// A manifest that names more photos than `maxPhotos` gives at most `maxPhotos` photos, so a timeline of another day
    /// also holds at most six bitmaps.
    @Test func theReaderTakesAtMostSixPhotos() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = MemoryKeychainStore()
        let folder = OnThisDayWidgetFolder(url: root, keychain: keychain)
        let store = OnThisDayWidgetStore(folder: folder)
        let photos = (1...6).map { years in
            OnThisDayWidgetStore.Photo(
                yearsAgo: years, uid: PhotoUID(volumeID: "v", nodeID: "photo-\(years)"),
                jpeg: Data(repeating: UInt8(years), count: 500))
        }
        #expect(
            store.write(
                day: Self.day, timeZone: Self.vienna, hasMemories: true, hasEarlierPhotos: true, photos: photos,
                generation: store.newWriteGeneration()))
        // The manifest names each stored photo twice: twelve entries.
        let keys = try #require(try folder.storedKeys())
        let name = OnThisDayWidgetFolder.manifestName
        let url = root.appendingPathComponent(name)
        let plain = try #require(OnThisDayWidgetFolder.open(try Data(contentsOf: url), name: name, keys: keys))
        var json = try #require(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
        let entries = try #require(json["photos"] as? [Any])
        json["photos"] = entries + entries
        try OnThisDayWidgetFolder.seal(try JSONSerialization.data(withJSONObject: json), name: name, keys: keys)
            .write(to: url)
        // The written manifest names twelve photos, so a reader without the cap would give more than six.
        let written = try #require(OnThisDayWidgetFolder.open(try Data(contentsOf: url), name: name, keys: keys))
        let writtenJSON = try #require(try JSONSerialization.jsonObject(with: written) as? [String: Any])
        #expect((writtenJSON["photos"] as? [Any])?.count == 2 * OnThisDayWidgetLimits.maxPhotos)
        for now in [Self.day.start.addingTimeInterval(3_600), Self.day.end.addingTimeInterval(3 * 86_400)] {
            let content = folder.read(now: now, timeZone: Self.vienna, calendar: Self.calendar).content
            #expect(try Self.photos(in: content).count == OnThisDayWidgetLimits.maxPhotos)
        }
    }

    private static func photos(in content: OnThisDayWidgetContent?) throws -> [OnThisDayWidgetPhoto] {
        switch content {
        case .photos(let photos), .otherDayPhotos(let photos): photos
        default: throw CocoaError(.featureUnsupported)
        }
    }

    /// A square JPEG with a gradient of `side` pixels.
    private static func jpeg(side: Int, shade: Double) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
            let gradient = CGGradient(
                colorsSpace: space,
                colors: [
                    CGColor(red: shade, green: 0.4, blue: 0.8, alpha: 1),
                    CGColor(red: 0.9, green: 0.8, blue: 0.2, alpha: 1),
                ]
                    as CFArray, locations: [0, 1])
        else { return nil }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: side, y: side), options: [])
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
