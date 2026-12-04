import Foundation
import ImageIO

/// The index of the widget folder: the day it is valid for and one entry per stored photo. It holds no photo name, no
/// account identifier and no Proton identifier; the day and the number of years together reveal the capture day.
public struct OnThisDayWidgetManifest: Codable, Equatable, Sendable {
    public struct Photo: Codable, Equatable, Sendable {
        /// Calendar years between the photo's day and the manifest's day. Always at least 1.
        public let yearsAgo: Int
        /// The opaque name of the sealed photo file in the widget folder.
        public let fileName: String
        /// The token of the photo's link (`OnThisDayWidgetLink`), never its identity.
        public let linkToken: String

        public init(yearsAgo: Int, fileName: String, linkToken: String) {
            self.yearsAgo = yearsAgo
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
    /// The stored photos, newest year first.
    public let photos: [Photo]

    public init(day: DateInterval, timeZoneIdentifier: String, hasMemories: Bool, photos: [Photo]) {
        version = Self.currentVersion
        isPreparing = false
        validFrom = day.start
        validUntil = day.end
        self.timeZoneIdentifier = timeZoneIdentifier
        self.hasMemories = hasMemories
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
    /// The stored day is not today, or none of today's photos is stored yet: "Open the app to see today's memories."
    case openApp
    /// A confirmed day without memories.
    case noMemories
    /// Today's photos, newest year first.
    case photos([OnThisDayWidgetPhoto])
}

/// One stored photo: its number of years, the token of its link and, where the family draws a photo, the opened JPEG
/// of at most `OnThisDayWidgetLimits.maxPixelSize` on its longest side.
public struct OnThisDayWidgetPhoto: Equatable, Sendable {
    public let yearsAgo: Int
    /// Nil when the photo file was not read, as for the Lock Screen families, which never draw a photo.
    public let jpeg: Data?
    /// The token that a tap on the photo opens; nil where the widget links to the On This Day area only.
    public let linkToken: String?

    public init(yearsAgo: Int, jpeg: Data?, linkToken: String? = nil) {
        self.yearsAgo = yearsAgo
        self.jpeg = jpeg
        self.linkToken = linkToken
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
