import Foundation
import ImageIO

/// The index of the widget folder: the day it is valid for and one entry per stored photo. It holds no photo name, no
/// account identifier and no Proton identifier; the day and the number of years together reveal the capture day. On a
/// day without memories it also holds one bit about the whole library: whether a photo from an earlier year that is
/// not hidden exists (`hasEarlierPhotos`). It never says whether a hidden photo exists.
public struct OnThisDayWidgetManifest: Codable, Equatable, Sendable {
    public struct Photo: Codable, Equatable, Sendable {
        /// Calendar years between the photo's day and the manifest's day. Always at least 1.
        public let yearsAgo: Int
        /// The number of visible memories in this year. Older entries omit it.
        public let photoCount: Int?
        /// The opaque name of the sealed photo file in the widget folder.
        public let fileName: String
        /// The token of the photo's link (`OnThisDayWidgetLink`), never its identity.
        public let linkToken: String

        public init(yearsAgo: Int, fileName: String, linkToken: String, photoCount: Int? = nil) {
            self.yearsAgo = yearsAgo
            self.photoCount = photoCount
            self.fileName = fileName
            self.linkToken = linkToken
        }
    }

    public static let currentVersion = 1

    public let version: Int
    /// True between turning the widget on and the first export of the day: the widget shows its placeholder.
    public let isPreparing: Bool
    /// The start of the day that the photos belong to.
    public let validFrom: Date
    /// The start of the next day. From then on the widget shows no photo.
    public let validUntil: Date
    /// The time zone of the day; in another time zone the stored day is not today.
    public let timeZoneIdentifier: String
    /// True when the day has memories, also while none of their thumbnails is stored yet.
    public let hasMemories: Bool
    /// False when the library has no photo that is not hidden from a year before the stored day's, the On This Day
    /// area's answer; then a day without memories shows the widget's own text for it. Nil in a manifest written before
    /// this field existed, which reads as true.
    public let hasEarlierPhotos: Bool?
    /// The stored photos, newest year first.
    public let photos: [Photo]

    public init(
        day: DateInterval, timeZoneIdentifier: String, hasMemories: Bool, hasEarlierPhotos: Bool, photos: [Photo]
    ) {
        version = Self.currentVersion
        isPreparing = false
        validFrom = day.start
        validUntil = day.end
        self.timeZoneIdentifier = timeZoneIdentifier
        self.hasMemories = hasMemories
        self.hasEarlierPhotos = hasEarlierPhotos
        self.photos = photos
    }

    /// The state after the widget was turned on and before its first export: no day, no photo.
    public static let preparing = OnThisDayWidgetManifest(preparing: ())

    private init(preparing: Void) {
        version = Self.currentVersion
        isPreparing = true
        validFrom = .distantPast
        validUntil = .distantPast
        timeZoneIdentifier = ""
        hasMemories = false
        hasEarlierPhotos = nil
        photos = []
    }

    /// True while `date` lies in the stored day of the stored time zone.
    public func isValid(at date: Date, timeZone: TimeZone) -> Bool {
        version == Self.currentVersion && !isPreparing && timeZone.identifier == timeZoneIdentifier
            && validFrom <= date && date < validUntil
    }
}

/// What the widget can show from the folder at one moment.
public enum OnThisDayWidgetContent: Equatable, Sendable {
    /// No key and no folder: the widget is off, or nobody is signed in.
    case off
    /// The folder cannot be read yet, before the first unlock after a restart: the widget shows the system placeholder
    /// and asks again later by itself.
    case locked
    /// The app has not finished the folder: turned on and not yet exported, a delete in progress, or a file that does
    /// not open; also a Keychain read error other than `errSecInteractionNotAllowed`, which asks again after an hour.
    /// The widget shows the system placeholder until the app writes or deletes the folder and reloads it.
    case preparing
    /// No photo of the stored day is stored or opens: "Open the app to see today's memories."
    case openApp
    /// A confirmed day without memories.
    case noMemories
    /// A confirmed day without memories in a library without a photo that is not hidden from an earlier year: the
    /// widget's own short text for it (`OnThisDayWidgetText.noEarlierPhotosKey`).
    case noEarlierPhotos
    /// Today's photos, newest year first.
    case photos([OnThisDayWidgetPhoto])
    /// The photos of the last stored day when that day is not today, newest year first: usually an earlier day; also
    /// the day of another time zone, or a later day after the clock went back. They stay until the app writes the
    /// folder again, and show their capture date, never a number of years.
    case otherDayPhotos([OnThisDayWidgetPhoto])
}

/// One stored photo: its number of years, the token of its link and, where the family draws a photo, the opened JPEG
/// of at most `OnThisDayWidgetLimits.maxPixelSize` on its longest side.
public struct OnThisDayWidgetPhoto: Equatable, Sendable {
    public let yearsAgo: Int
    public let photoCount: Int?
    /// Nil when the photo file was not read, as for the Lock Screen families, which never draw a photo.
    public let jpeg: Data?
    /// The token that a tap on the photo opens; nil where the widget links to the On This Day area only.
    public let linkToken: String?
    /// The day the photo was taken, from the stored day and the number of years; nil where it is not known. A photo of
    /// another day than today shows it instead of its number of years.
    public let captureDay: OnThisDayWidgetCaptureDay?
    /// The JPEG decoded once for a whole timeline (`OnThisDayWidgetTimeline.timeline`), which every entry of that
    /// timeline shares; nil before. Not part of the photo's equality.
    public let decoded: CGImage?

    public init(
        yearsAgo: Int, jpeg: Data?, linkToken: String? = nil, captureDay: OnThisDayWidgetCaptureDay? = nil,
        decoded: CGImage? = nil, photoCount: Int? = nil
    ) {
        self.yearsAgo = yearsAgo
        self.photoCount = photoCount
        self.jpeg = jpeg
        self.linkToken = linkToken
        self.captureDay = captureDay
        self.decoded = decoded
    }

    /// The same photo with `decoder`'s image of its JPEG; a photo without a JPEG stays as it is.
    func decoding(with decoder: OnThisDayWidgetPhotoDecoder) -> OnThisDayWidgetPhoto {
        guard let jpeg else { return self }
        return OnThisDayWidgetPhoto(
            yearsAgo: yearsAgo, jpeg: jpeg, linkToken: linkToken, captureDay: captureDay,
            decoded: decoder.decode(jpeg), photoCount: photoCount)
    }

    public static func == (lhs: OnThisDayWidgetPhoto, rhs: OnThisDayWidgetPhoto) -> Bool {
        lhs.yearsAgo == rhs.yearsAgo && lhs.jpeg == rhs.jpeg && lhs.linkToken == rhs.linkToken
            && lhs.captureDay == rhs.captureDay && lhs.photoCount == rhs.photoCount
    }
}

/// Decodes the opened JPEG of a stored photo into the bitmap that the widget draws. Injectable, so a test can count
/// the decodes.
public struct OnThisDayWidgetPhotoDecoder: Sendable {
    public let decode: @Sendable (Data) -> CGImage?

    public init(decode: @escaping @Sendable (Data) -> CGImage?) {
        self.decode = decode
    }

    /// An ImageIO thumbnail of at most `OnThisDayWidgetLimits.maxPixelSize` on its longest side, decoded at once rather
    /// than at each draw, so one bitmap of at most 600 x 600 pixels serves every entry.
    public static let downsampling = OnThisDayWidgetPhotoDecoder { jpeg in
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: OnThisDayWidgetLimits.maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// The capture day of a stored photo: the stored day, `yearsAgo` calendar years earlier, in the calendar and time zone
/// of the stored day.
public struct OnThisDayWidgetCaptureDay: Equatable, Sendable {
    /// The start of the capture day.
    public let start: Date
    /// The calendar of the stored day, with its time zone.
    public let calendar: Calendar
    /// False when the photo can also be from a later day of that month: the stored day is the last day of its month
    /// and the capture year's month is longer, for example February 29 shown on February 28 of a common year. The
    /// label then shows the month and the year only.
    public let knowsDay: Bool

    /// Nil when `yearsAgo` is below 1 or the calendar cannot go back that far. The calendar is the widget's current
    /// one; the stored day does not record the calendar it was written in.
    public init?(storedDay: Date, yearsAgo: Int, calendar: Calendar) {
        let storedStart = calendar.startOfDay(for: storedDay)
        guard yearsAgo >= 1, let shifted = calendar.date(byAdding: .year, value: -yearsAgo, to: storedStart) else {
            return nil
        }
        let start = calendar.startOfDay(for: shifted)
        // At the lower limit of its dates a calendar does not go back a year: it keeps the day, or jumps to a later
        // date. Either way there is no capture day, so no photo.
        guard start < storedStart else { return nil }
        let storedEndsItsMonth =
            calendar.dateInterval(of: .day, for: storedStart)?.end
            == calendar.dateInterval(of: .month, for: storedStart)?.end
        let captureEndsItsMonth =
            calendar.dateInterval(of: .day, for: start)?.end == calendar.dateInterval(of: .month, for: start)?.end
        self.start = start
        self.calendar = calendar
        knowsDay = !storedEndsItsMonth || captureEndsItsMonth
    }

    /// The capture date for `locale`, for example "Dec 4, 2023"; the month and the year only, for example "February
    /// 2024", when the day is not certain.
    public func label(locale: Locale) -> String {
        let style = Self.style(calendar: calendar, locale: locale)
        return knowsDay
            ? start.formatted(style.day().month(.abbreviated).year())
            : start.formatted(style.month(.wide).year())
    }

    /// The capture year for `locale`, as its calendar writes it: "2023", or "令和5年" in the Japanese calendar, never a
    /// bare number that could read as a number of years.
    public func yearLabel(locale: Locale) -> String {
        Self.yearLabel(for: start, calendar: calendar, locale: locale)
    }

    public static func yearLabel(for date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(style(calendar: calendar, locale: locale).year())
    }

    private static func style(calendar: Calendar, locale: Locale) -> Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }
}

/// The caps of the widget folder.
public enum OnThisDayWidgetLimits {
    /// At most this many photos: the first card of each of the newest year stacks.
    public static let maxPhotos = 6
    /// The longest side of a stored photo, in pixels.
    public static let maxPixelSize = 600
    /// All sealed files of the folder together, manifest included, in bytes; also while a write runs.
    public static let maxFolderBytes = 1_500_000
}

extension OnThisDayWidgetPhoto {
    /// The opened JPEG as an image, the same on iOS and macOS; nil when no file was read or it does not decode.
    public var image: CGImage? {
        jpeg.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, nil)
        }
    }
}
