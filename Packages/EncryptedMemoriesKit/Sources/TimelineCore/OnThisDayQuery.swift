import Foundation
import PhotosCore

/// The photos and videos of one earlier year whose capture day has the reference day's month and day.
public struct OnThisDayStack: Identifiable, Equatable, Sendable {
    /// Stable for the calendar day of this stack, for example `on-this-day-1-2025-11-28` (era, year, month, day).
    public let id: String
    /// Calendar years between this stack's day and the reference day. Always at least 1.
    public let yearsAgo: Int
    /// The local calendar day of the matching items in the calendar of the query. When the reference day is the last
    /// day of its month and this year's month is longer, the interval also covers the later days of this year's month,
    /// for example February 29 when February 28 of a common year is the reference day.
    public let dayInterval: DateInterval
    /// The matching items in canonical timeline order (oldest first), with their library identity.
    public let items: [PhotoItem]

    public init(id: String, yearsAgo: Int, dayInterval: DateInterval, items: [PhotoItem]) {
        self.id = id
        self.yearsAgo = yearsAgo
        self.dayInterval = dayInterval
        self.items = items
    }
}

/// Selects the library items that were captured on the reference day's month and day in earlier calendar years.
///
/// Rules:
/// - The calendar and its time zone decide the day of an item, exactly like the library's date grouping does.
/// - Only earlier calendar years match. The reference year and every later date never match.
/// - Years are counted by the calendar, so an era change (for example Heisei to Reiwa) keeps counting.
/// - A day matches its own month and day. When the reference day is the last day of its month, an earlier year whose
///   month is longer also contributes the days that the reference month lacks, after that year's own day. In a common
///   year February 28 therefore shows February 28 and the February 29 of earlier leap years; in a leap year February 29
///   shows only February 29 and February 28 only February 28. March 1 never shows a leap day. The calendar decides month
///   lengths and leap days, so the same rule covers the variable months of other calendars. A month that a year does
///   not have, such as a leap month, produces no stack.
/// - The capture date is used as the library shows it. No date, including the Unix epoch, gets a special rule.
/// - Items keep their library identity: Live Photos, series and videos appear exactly as the library lists them.
/// - A photo in `excluding`, a memory that the person hid, never matches. A year whose photos are all hidden produces
///   no stack.
///
/// The snapshot is in canonical order, which sorts by the whole capture second first. The search visits only years
/// that hold photos: after each year it jumps straight to the year of the latest photo before that day. A year costs
/// a few binary searches plus its matching items, never a scan of the library, and a photo with a capture time far
/// in the past (for example a millisecond value stored as seconds) costs one jump, not a walk through the years.
/// Every step goes back at least one year, so the walk ends at the earliest photo; it also ends when the calendar stops
/// moving backwards at the limit of its dates.
public enum OnThisDayQuery {
    public static func stacks(
        in snapshot: TimelineSnapshot,
        referenceDate: Date,
        calendar: Calendar,
        excluding hidden: Set<PhotoUID> = []
    ) -> [OnThisDayStack] {
        stacks(in: snapshot.items, referenceDate: referenceDate, calendar: calendar, excluding: hidden)
    }

    /// The search over any capture-sorted collection; tests count its reads.
    static func stacks<Items: RandomAccessCollection>(
        in items: Items,
        referenceDate: Date,
        calendar: Calendar,
        excluding hidden: Set<PhotoUID> = []
    ) -> [OnThisDayStack] where Items.Element == PhotoItem {
        guard let earliest = items.first?.captureTime else { return [] }
        let referenceDay = calendar.startOfDay(for: referenceDate)
        let wanted = calendar.dateComponents([.month, .day, .isLeapMonth], from: referenceDay)
        let endsItsMonth =
            calendar.dateInterval(of: .day, for: referenceDay)?.end
            == calendar.dateInterval(of: .month, for: referenceDay)?.end

        var result: [OnThisDayStack] = []
        var yearsAgo = 1
        var previousStart: Date?
        while let candidate = calendar.date(byAdding: .year, value: -yearsAgo, to: referenceDay),
            let day = calendar.dateInterval(of: .day, for: candidate)
        {
            // At the limit of its dates the calendar clamps instead of moving earlier: that ends the search.
            if let previousStart, day.start >= previousStart { break }
            previousStart = day.start
            // On the last day of the reference month, the days that only this year's month has join this day.
            let monthEnd = endsItsMonth ? calendar.dateInterval(of: .month, for: day.start)?.end : nil
            let end = max(monthEnd ?? day.end, day.end)
            if end <= earliest { break }
            let parts = calendar.dateComponents([.era, .year, .month, .day, .isLeapMonth], from: day.start)
            // Adding years clamps a missing day (February 29 becomes February 28). Such a year has no match.
            if parts.month == wanted.month, parts.day == wanted.day, parts.isLeapMonth == wanted.isLeapMonth {
                let interval = DateInterval(start: day.start, end: end)
                let range = items.indices(capturedIn: interval.start..<interval.end)
                let matches = hidden.isEmpty ? Array(items[range]) : items[range].filter { !hidden.contains($0.uid) }
                if !matches.isEmpty {
                    result.append(
                        OnThisDayStack(
                            id: stackID(parts),
                            yearsAgo: yearsAgo,
                            dayInterval: interval,
                            items: matches
                        ))
                }
            }
            // Years between this day and the latest earlier photo hold no photos at all: jump to that photo's year.
            let firstOnOrAfter = items.indices(capturedIn: day.start..<day.start).lowerBound
            guard firstOnOrAfter > items.startIndex else { break }
            let latestEarlier = items[items.index(before: firstOnOrAfter)].captureTime
            let elapsed = calendar.dateComponents([.year], from: latestEarlier, to: referenceDay).year ?? 0
            yearsAgo = max(yearsAgo + 1, elapsed)
        }
        return result
    }

    /// How many days after the reference day the search for the next memory looks at most. A Gregorian year fits,
    /// February 29 included. The longer leap years of a lunisolar calendar (383 to 385 days) and its leap months can
    /// put the next memory beyond it.
    public static let nextMemorySearchDays = 366

    /// True when `snapshot` holds a photo from an earlier calendar year than the year of `referenceDate`, in
    /// `calendar`, that is not in `excluding`: a photo taken before the start of the current year. A photo from this
    /// year, also one from this morning, does not count, because it is a memory only from next year on. Only with such
    /// a photo does the model search for the next memory; without one it says that memories need a photo from an
    /// earlier year. With one, `nextMemoryDay` can still find no day, for example after a leap month or across the
    /// longer leap year of a lunisolar calendar. Reads the earliest photos up to the first one that is not hidden.
    public static func hasPhotoBeforeYear(
        of referenceDate: Date, in snapshot: TimelineSnapshot, calendar: Calendar,
        excluding hidden: Set<PhotoUID> = []
    ) -> Bool {
        guard let earliest = snapshot.items.first(where: { !hidden.contains($0.uid) })?.captureTime,
            let year = calendar.dateInterval(of: .year, for: referenceDate)
        else { return false }
        return earliest < year.start
    }

    /// The start of the first day after `referenceDate` that has memories under the rules of `stacks`, in `calendar`,
    /// or nil when no day of the next `nextMemorySearchDays` has one. Nil does not mean that the library has no
    /// earlier photo: `hasPhotoBeforeYear(of:in:calendar:excluding:)` decides that. Each day costs the per-day search of
    /// `stacks`, a few probes per year that holds photos; the search stops at the first match, and ends early when its
    /// task is cancelled.
    public static func nextMemoryDay(
        after referenceDate: Date, in snapshot: TimelineSnapshot, calendar: Calendar,
        excluding hidden: Set<PhotoUID> = []
    ) -> Date? {
        nextMemoryDay(after: referenceDate, in: snapshot.items, calendar: calendar, excluding: hidden)
    }

    static func nextMemoryDay<Items: RandomAccessCollection>(
        after referenceDate: Date, in items: Items, calendar: Calendar, excluding hidden: Set<PhotoUID> = []
    ) -> Date? where Items.Element == PhotoItem {
        let referenceDay = calendar.startOfDay(for: referenceDate)
        for offset in 1...nextMemorySearchDays {
            guard !Task.isCancelled, let day = calendar.date(byAdding: .day, value: offset, to: referenceDay) else {
                return nil
            }
            if !stacks(in: items, referenceDate: day, calendar: calendar, excluding: hidden).isEmpty {
                return calendar.startOfDay(for: day)
            }
        }
        return nil
    }

    private static func stackID(_ parts: DateComponents) -> String {
        let leap = parts.isLeapMonth == true ? "L" : ""
        return "on-this-day-\(parts.era ?? 0)-\(parts.year ?? 0)-\(leap)\(parts.month ?? 0)-\(parts.day ?? 0)"
    }
}

extension RandomAccessCollection where Element == PhotoItem {
    /// The positions of the items captured in `range`. The collection must be sorted by capture second, as
    /// `TimelineSnapshot.items` is. A bound on a whole second keeps the search exact under subsecond order.
    func indices(capturedIn range: Range<Date>) -> Range<Index> {
        let lower = partitionIndex { $0.captureTime >= range.lowerBound }
        let upper = self[lower...].partitionIndex { $0.captureTime >= range.upperBound }
        return lower..<upper
    }

    private func partitionIndex(where belongsToUpperPart: (PhotoItem) -> Bool) -> Index {
        var low = startIndex
        var count = self.count
        while count > 0 {
            let half = count / 2
            let middle = index(low, offsetBy: half)
            if belongsToUpperPart(self[middle]) {
                count = half
            } else {
                low = index(after: middle)
                count -= half + 1
            }
        }
        return low
    }
}
