import Foundation
import PhotosCore
import Testing

@testable import TimelineCore

@Suite struct OnThisDayQueryTests {
    // MARK: Matching rule

    @Test func earlierYearsWithTheSameMonthAndDayFormOneStackEachNewestYearFirst() {
        let calendar = vienna
        let oneYear = [item("a1", 2025, 11, 28, hour: 9), item("a2", 2025, 11, 28, hour: 18)]
        let threeYears = [item("c1", 2023, 11, 28, hour: 12)]
        let noise = [
            item("other-day", 2025, 11, 27, hour: 12),
            item("other-month", 2024, 10, 28, hour: 12),
            item("this-year", 2026, 11, 28, hour: 8),
        ]
        let snapshot = TimelineSnapshot(orderedItems: sorted(oneYear + threeYears + noise))

        let stacks = OnThisDayQuery.stacks(
            in: snapshot, referenceDate: date(2026, 11, 28, hour: 15), calendar: calendar)

        #expect(stacks.map(\.yearsAgo) == [1, 3])
        #expect(stacks[0].items.map(\.uid) == oneYear.map(\.uid))
        #expect(stacks[1].items.map(\.uid) == threeYears.map(\.uid))
        #expect(stacks[0].dayInterval == calendar.dateInterval(of: .day, for: date(2025, 11, 28, hour: 12)))
        #expect(Set(stacks.map(\.id)).count == 2)
    }

    @Test func theReferenceYearAndFutureDatesNeverMatch() {
        let snapshot = TimelineSnapshot(orderedItems: [
            item("today", 2026, 11, 28, hour: 7),
            item("future", 2027, 11, 28, hour: 7),
        ])

        let stacks = OnThisDayQuery.stacks(
            in: snapshot, referenceDate: date(2026, 11, 28, hour: 15), calendar: vienna)

        #expect(stacks.isEmpty)
    }

    @Test func theDayFollowsTheCalendarTimeZoneAtBothBoundaries() {
        let calendar = vienna
        // 23:59:59 and 00:00:00 local time on the edges of 28 November 2025 (UTC+1).
        let firstSecond = calendar.date(from: DateComponents(year: 2025, month: 11, day: 28))!
        let lastSecond = firstSecond.addingTimeInterval(24 * 3600 - 1)
        let before = firstSecond.addingTimeInterval(-1)
        let after = firstSecond.addingTimeInterval(24 * 3600)
        let snapshot = TimelineSnapshot(orderedItems: [
            PhotoItem(uid: uid("before"), captureTime: before, mediaType: "image/jpeg"),
            PhotoItem(uid: uid("first"), captureTime: firstSecond, mediaType: "image/jpeg"),
            PhotoItem(uid: uid("last"), captureTime: lastSecond, mediaType: "image/jpeg"),
            PhotoItem(uid: uid("after"), captureTime: after, mediaType: "image/jpeg"),
        ])

        let stacks = OnThisDayQuery.stacks(
            in: snapshot, referenceDate: date(2026, 11, 28, hour: 1), calendar: calendar)

        #expect(stacks.count == 1)
        #expect(stacks.first?.items.map(\.uid) == [uid("first"), uid("last")])
    }

    @Test func aDaylightSavingDayKeepsItsWholeLocalDay() {
        let calendar = vienna
        // 30 March 2025 has 23 hours in Vienna. Both ends of that local day must match.
        let start = calendar.date(from: DateComponents(year: 2025, month: 3, day: 30))!
        let end = calendar.date(from: DateComponents(year: 2025, month: 3, day: 31))!
        let snapshot = TimelineSnapshot(orderedItems: [
            PhotoItem(uid: uid("early"), captureTime: start, mediaType: "image/jpeg"),
            PhotoItem(uid: uid("late"), captureTime: end.addingTimeInterval(-1), mediaType: "image/jpeg"),
            PhotoItem(uid: uid("next"), captureTime: end, mediaType: "image/jpeg"),
        ])

        let stacks = OnThisDayQuery.stacks(
            in: snapshot, referenceDate: date(2026, 3, 30, hour: 12), calendar: calendar)

        #expect(stacks.first?.items.map(\.uid) == [uid("early"), uid("late")])
    }

    // MARK: Leap day

    @Test func onFebruary29OnlyFebruary29OfEarlierLeapYearsMatches() {
        let snapshot = TimelineSnapshot(
            orderedItems: sorted([
                item("leap-2024", 2024, 2, 29),
                item("leap-2020", 2020, 2, 29),
                item("feb-28-2025", 2025, 2, 28),
                item("mar-1-2025", 2025, 3, 1),
                item("feb-28-2024", 2024, 2, 28),
            ]))

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2028, 2, 29), calendar: vienna)

        #expect(stacks.map(\.yearsAgo) == [4, 8])
        #expect(stacks.flatMap(\.items).map(\.uid) == [uid("leap-2024"), uid("leap-2020")])
    }

    @Test func inAYearWithoutFebruary29LeapDayPhotosMoveNowhere() {
        let snapshot = TimelineSnapshot(
            orderedItems: sorted([item("leap-2024", 2024, 2, 29), item("feb-28-2025", 2025, 2, 28)]))

        let february28 = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 2, 28), calendar: vienna)
        let march1 = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 3, 1), calendar: vienna)

        #expect(february28.flatMap(\.items).map(\.uid) == [uid("feb-28-2025")])
        #expect(march1.isEmpty)
    }

    // MARK: Calendars and eras

    @Test func aJapaneseEraChangeKeepsCountingCalendarYears() {
        var calendar = Calendar(identifier: .japanese)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        // 3 May 2018 is Heisei 30; 3 May 2026 is Reiwa 8. Era-relative year integers alone would not compare.
        let heisei = calendar.date(from: DateComponents(era: 235, year: 30, month: 5, day: 3, hour: 12))!
        let reiwa = calendar.date(from: DateComponents(era: 236, year: 8, month: 5, day: 3, hour: 12))!
        let snapshot = TimelineSnapshot(orderedItems: [
            PhotoItem(uid: uid("heisei"), captureTime: heisei, mediaType: "image/jpeg")
        ])

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: reiwa, calendar: calendar)

        #expect(stacks.map(\.yearsAgo) == [8])
        #expect(stacks.first?.items.map(\.uid) == [uid("heisei")])
    }

    @Test(arguments: [Calendar.Identifier.gregorian, .japanese, .hebrew, .chinese])
    func everyCalendarMatchesItsOwnMonthAndDay(_ identifier: Calendar.Identifier) {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        let reference = vienna.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12))!
        let oneYearEarlier = calendar.date(byAdding: .year, value: -1, to: reference)!
        let dayBefore = calendar.date(byAdding: .day, value: -1, to: oneYearEarlier)!
        let snapshot = TimelineSnapshot(orderedItems: [
            PhotoItem(uid: uid("day-before"), captureTime: dayBefore, mediaType: "image/jpeg"),
            PhotoItem(uid: uid("match"), captureTime: oneYearEarlier, mediaType: "image/jpeg"),
        ])

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: reference, calendar: calendar)

        let expected = calendar.dateComponents([.month, .day], from: reference)
        #expect(stacks.map(\.yearsAgo) == [1])
        #expect(stacks.first?.items.map(\.uid) == [uid("match")])
        #expect(calendar.dateComponents([.month, .day], from: stacks.first!.dayInterval.start) == expected)
    }

    // MARK: Library representation

    @Test func photosVideosAndLivePhotosKeepTheirLibraryIdentityAndAreCounted() {
        let live = PhotoItem(
            uid: uid("live"), captureTime: date(2025, 11, 28, hour: 8), mediaType: "image/heic", isLivePhoto: true,
            relatedVideoID: "live-video")
        let video = PhotoItem(
            uid: uid("video"), captureTime: date(2025, 11, 28, hour: 9), mediaType: "video/quicktime",
            durationSeconds: 12)
        let photo = item("photo", 2025, 11, 28, hour: 10)
        let duplicateIdentity = PhotoItem(
            uid: uid("photo"), captureTime: date(2025, 11, 28, hour: 10), mediaType: "image/jpeg")
        let snapshot = TimelineSnapshot(orderedItems: [live, video, photo, duplicateIdentity])

        let stack = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 11, 28), calendar: vienna).first

        #expect(stack?.items.map(\.uid) == [live.uid, video.uid, photo.uid])
        #expect(stack?.items.first?.relatedVideoUID == PhotoUID(volumeID: "v", nodeID: "live-video"))
        #expect(stack?.photoCount == 2)
        #expect(stack?.videoCount == 1)
    }

    @Test func theUnixEpochIsAnOrdinaryCaptureDate() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let epoch = PhotoItem(uid: uid("epoch"), captureTime: Date(timeIntervalSince1970: 0), mediaType: "image/jpeg")
        let snapshot = TimelineSnapshot(orderedItems: [epoch])

        let january1 = OnThisDayQuery.stacks(
            in: snapshot, referenceDate: utc.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 9))!,
            calendar: utc)
        let january2 = OnThisDayQuery.stacks(
            in: snapshot, referenceDate: utc.date(from: DateComponents(year: 2026, month: 1, day: 2, hour: 9))!,
            calendar: utc)

        #expect(january1.map(\.yearsAgo) == [56])
        #expect(january2.isEmpty)
    }

    @Test func aSubsecondOrderInsideTheLastSecondOfTheDayStaysInTheStack() {
        let calendar = vienna
        let end = calendar.date(from: DateComponents(year: 2025, month: 11, day: 29))!
        let lastSecond = end.addingTimeInterval(-1)
        // Both share the last whole second; the second sorts first by its exact time but has the later listing time.
        let a = PhotoItem(
            uid: uid("a"), captureTime: lastSecond.addingTimeInterval(0.9), mediaType: "image/jpeg")
        var b = PhotoItem(uid: uid("b"), captureTime: lastSecond, mediaType: "image/jpeg")
        b.timelineOrder = TimelineOrderMetadata(exactCaptureTime: lastSecond.addingTimeInterval(0.95))
        let next = PhotoItem(uid: uid("next"), captureTime: end, mediaType: "image/jpeg")
        let snapshot = TimelineSnapshot(orderedItems: [a, b, next])

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 11, 28), calendar: calendar)

        #expect(Set(stacks.first?.items.map(\.uid) ?? []) == [uid("a"), uid("b")])
    }

    @Test func anEmptyLibraryHasNoStacks() {
        #expect(OnThisDayQuery.stacks(in: TimelineSnapshot(), referenceDate: date(2026, 1, 1), calendar: vienna).isEmpty)
    }

    @Test func aLargeLibraryIsQueriedWithoutScanningEveryItem() {
        // 120,000 items over 33 years, sorted. The query reads only the matching days.
        let calendar = vienna
        let start = calendar.date(from: DateComponents(year: 1993, month: 1, day: 1, hour: 12))!
        let items = (0..<120_000).map { index in
            PhotoItem(
                uid: uid("i\(index)"), captureTime: start.addingTimeInterval(Double(index) * 8_700),
                mediaType: "image/jpeg")
        }
        let snapshot = TimelineSnapshot(orderedItems: items)
        let reference = date(2026, 6, 15)

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<20 { _ = OnThisDayQuery.stacks(in: snapshot, referenceDate: reference, calendar: calendar) }
        }
        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: reference, calendar: calendar)

        let expected = items.filter {
            let parts = calendar.dateComponents([.year, .month, .day], from: $0.captureTime)
            return parts.month == 6 && parts.day == 15 && parts.year! < 2026
        }
        #expect(stacks.flatMap(\.items).map(\.uid) == sortedByYearDescending(expected, calendar: calendar))
        // A full scan with calendar math per item takes far longer than this bound; 20 queries share it.
        #expect(elapsed < .seconds(2))
    }

    // MARK: Fixtures

    private var vienna: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        return calendar
    }

    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        vienna.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func item(_ id: String, _ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> PhotoItem {
        PhotoItem(uid: uid(id), captureTime: date(year, month, day, hour: hour), mediaType: "image/jpeg")
    }

    private func sorted(_ items: [PhotoItem]) -> [PhotoItem] {
        items.sorted(by: TimelineOrder.areInIncreasingOrder)
    }

    private func sortedByYearDescending(_ items: [PhotoItem], calendar: Calendar) -> [PhotoUID] {
        let byYear = Dictionary(grouping: items) { calendar.component(.year, from: $0.captureTime) }
        return byYear.keys.sorted(by: >).flatMap { byYear[$0]!.map(\.uid) }
    }
}
