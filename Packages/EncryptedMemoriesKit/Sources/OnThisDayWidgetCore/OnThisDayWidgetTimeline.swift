import Foundation

/// The widget timeline: today's photos in turn, one entry per hour. At the end of the stored day the same photos stay,
/// now with their capture date instead of their number of years, until the app writes the next day; a day without a
/// stored photo ends with the open-app text.
public enum OnThisDayWidgetTimeline {
    public struct Entry: Equatable, Sendable {
        public let date: Date
        public let content: OnThisDayWidgetContent
        /// The photo of this entry, an index into the photos of `content`; nil for every other content.
        public let photoIndex: Int?

        public init(date: Date, content: OnThisDayWidgetContent, photoIndex: Int? = nil) {
            self.date = date
            self.content = content
            self.photoIndex = photoIndex
        }
    }

    /// One photo shows for this long.
    public static let rotation: TimeInterval = 3600
    /// At most this many photo entries per timeline, plus the entry at the end of the day; the widget then asks for the
    /// next timeline. Each entry is a rendered view that WidgetKit can keep, so fewer entries hold less memory.
    public static let maxPhotoEntries = OnThisDayWidgetLimits.maxPhotos
    /// A later photo entry comes at least this long after the one before it. The entry at the end of the day comes
    /// at its time also when the last photo entry is closer, for example when `now` is a few minutes before midnight.
    public static let minimumSpacing: TimeInterval = 300
    /// A locked folder asks for a new timeline after this long: the device may have been unlocked by then.
    public static let lockedRetry: TimeInterval = 15 * 60
    /// Another Keychain error asks for a new timeline after this long, at most 24 times a day: a passing error ends,
    /// and one that stays costs little of the widget's reload budget.
    public static let keychainFailureRetry: TimeInterval = 60 * 60

    /// The widget's timeline for one family: it reads the folder, and for a Lock Screen family only the manifest,
    /// never a photo file.
    public static func timeline(
        folder: OnThisDayWidgetFolder, surface: OnThisDayWidgetPresentation.Surface, now: Date,
        timeZone: TimeZone = .current, calendar: Calendar = .current,
        decoder: OnThisDayWidgetPhotoDecoder = .downsampling
    ) -> (entries: [Entry], nextReload: Date?) {
        let stored = folder.read(now: now, timeZone: timeZone, calendar: calendar, includePhotos: surface.drawsPhotos)
        let content = decoded(stored.content, with: decoder)
        return (
            entries(content: content, validUntil: stored.validUntil, now: now),
            nextReload(content: content, keychainFailed: stored.keychainFailed, validUntil: stored.validUntil, now: now)
        )
    }

    /// `content` with each photo's JPEG decoded once; every entry of the timeline shares these bitmaps.
    static func decoded(
        _ content: OnThisDayWidgetContent, with decoder: OnThisDayWidgetPhotoDecoder
    )
        -> OnThisDayWidgetContent
    {
        switch content {
        case .photos(let photos): .photos(photos.map { $0.decoding(with: decoder) })
        case .otherDayPhotos(let photos): .otherDayPhotos(photos.map { $0.decoding(with: decoder) })
        case .off, .locked, .preparing, .openApp, .noMemories, .noEarlierPhotos: content
        }
    }

    /// The entries from `now` on. `validUntil` is the end of the stored day, nil when the content belongs to no day.
    public static func entries(content: OnThisDayWidgetContent, validUntil: Date?, now: Date) -> [Entry] {
        switch content {
        case .off, .locked, .preparing: return [Entry(date: now, content: content)]
        case .otherDayPhotos(let photos) where !photos.isEmpty:
            // One round of the other day's photos, one per hour; then the widget reads the folder again.
            var entries: [Entry] = []
            var index = firstIndex(at: now, count: photos.count)
            for hour in 0..<photos.count {
                let date = now.addingTimeInterval(Double(hour) * rotation)
                entries.append(Entry(date: date, content: content, photoIndex: index))
                index = (index + 1) % photos.count
            }
            return entries
        case .otherDayPhotos: return [Entry(date: now, content: .openApp)]
        case .openApp, .noMemories, .noEarlierPhotos, .photos: break
        }
        guard let validUntil, now < validUntil else { return [Entry(date: now, content: .openApp)] }
        guard case .photos(let photos) = content, !photos.isEmpty else {
            return [Entry(date: now, content: content), Entry(date: validUntil, content: .openApp)]
        }
        var entries: [Entry] = []
        var date = now
        // Each hour starts with another photo, and a reload within the hour keeps the photo.
        var index = firstIndex(at: now, count: photos.count)
        repeat {
            entries.append(Entry(date: date, content: content, photoIndex: index))
            date = date.addingTimeInterval(rotation)
            index = (index + 1) % photos.count
        } while validUntil.timeIntervalSince(date) >= minimumSpacing && entries.count < maxPhotoEntries
        // From the end of the day the same photos show their capture date, never a number of years.
        entries.append(Entry(date: validUntil, content: .otherDayPhotos(photos), photoIndex: index))
        return entries
    }

    /// The photo that the hour of `date` starts with, so a reload within the hour keeps its photo.
    private static func firstIndex(at date: Date, count: Int) -> Int {
        let hour = Int((date.timeIntervalSinceReferenceDate / rotation).rounded(.down))
        return ((hour % count) + count) % count
    }

    /// When the widget asks for its next timeline by itself:
    /// - after `lockedRetry` while the folder is locked, and after `keychainFailureRetry` after another Keychain error;
    /// - for today's photos after their last entry, at most `maxPhotoEntries` hours on, or an hour after the end of the
    ///   day, whichever comes first; for the photos of another day after one round of
    ///   them, so their photos keep turning until the app writes the next day;
    /// - otherwise never, because only the app ends every other state, and it reloads every timeline when it writes or
    ///   deletes.
    public static func nextReload(
        content: OnThisDayWidgetContent, keychainFailed: Bool = false, validUntil: Date? = nil, now: Date
    ) -> Date? {
        if content == .locked { return now.addingTimeInterval(lockedRetry) }
        if keychainFailed { return now.addingTimeInterval(keychainFailureRetry) }
        switch content {
        case .photos(let photos) where !photos.isEmpty:
            // After the last photo entry, at most `maxPhotoEntries` hours on, or an hour after the end of the day.
            let afterTheEntries = now.addingTimeInterval(Double(maxPhotoEntries) * rotation)
            // Without the end of the day the timeline shows no photo and waits for the app.
            return validUntil.map { min($0.addingTimeInterval(rotation), afterTheEntries) }
        case .otherDayPhotos(let photos) where !photos.isEmpty:
            return now.addingTimeInterval(Double(photos.count) * rotation)
        default:
            return nil
        }
    }
}
