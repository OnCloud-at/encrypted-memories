import Foundation

/// The widget timeline: today's photos in turn, one entry per hour, and an own entry at the end of the stored day that
/// shows no photo, so a new day never shows yesterday's photos.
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
        timeZone: TimeZone = .current
    ) -> (entries: [Entry], nextReload: Date?) {
        let stored = folder.read(now: now, timeZone: timeZone, includePhotos: surface.drawsPhotos)
        return (
            entries(content: stored.content, validUntil: stored.validUntil, now: now),
            nextReload(content: stored.content, keychainFailed: stored.keychainFailed, now: now)
        )
    }

    /// The entries from `now` on. `validUntil` is the end of the stored day, nil when the content belongs to no day.
    public static func entries(content: OnThisDayWidgetContent, validUntil: Date?, now: Date) -> [Entry] {
        switch content {
        case .off, .locked, .preparing: return [Entry(date: now, content: content)]
        case .openApp, .noMemories, .photos: break
        }
        guard let validUntil, now < validUntil else { return [Entry(date: now, content: .openApp)] }
        var entries: [Entry]
        if case .photos(let photos) = content, !photos.isEmpty {
            entries = []
            var date = now
            // Each hour starts with another photo, and a reload within the hour keeps the photo.
            let hour = Int((now.timeIntervalSinceReferenceDate / rotation).rounded(.down))
            var index = ((hour % photos.count) + photos.count) % photos.count
            repeat {
                entries.append(Entry(date: date, content: content, photoIndex: index))
                date = date.addingTimeInterval(rotation)
                index = (index + 1) % photos.count
            } while validUntil.timeIntervalSince(date) >= minimumSpacing
        } else {
            entries = [Entry(date: now, content: content)]
        }
        entries.append(Entry(date: validUntil, content: .openApp))
        return entries
    }

    /// When the widget asks for its next timeline by itself: after `lockedRetry` while the folder is locked, after
    /// `keychainFailureRetry` after another Keychain error, otherwise never, because only the app ends every other
    /// state, and it reloads every timeline when it writes or deletes.
    public static func nextReload(content: OnThisDayWidgetContent, keychainFailed: Bool = false, now: Date) -> Date? {
        if content == .locked { return now.addingTimeInterval(lockedRetry) }
        return keychainFailed ? now.addingTimeInterval(keychainFailureRetry) : nil
    }
}
