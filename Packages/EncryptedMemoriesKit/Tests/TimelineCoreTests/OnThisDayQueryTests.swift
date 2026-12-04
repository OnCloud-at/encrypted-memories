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

    @Test func inACommonYearFebruary28AlsoShowsFebruary29OfEarlierLeapYearsInCaptureOrder() throws {
        let snapshot = TimelineSnapshot(
            orderedItems: sorted([
                item("feb-28-2025", 2025, 2, 28),
                item("feb-28-2024-evening", 2024, 2, 28, hour: 21),
                item("leap-2024-morning", 2024, 2, 29, hour: 8),
                item("leap-2024-noon", 2024, 2, 29, hour: 12),
                item("leap-2020", 2020, 2, 29),
                item("mar-1-2024", 2024, 3, 1, hour: 0),
                item("feb-27-2024", 2024, 2, 27),
            ]))

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 2, 28), calendar: vienna)

        try #require(stacks.map(\.yearsAgo) == [1, 2, 6])
        #expect(stacks.map(\.items.count) == [1, 3, 1])
        #expect(stacks[0].items.map(\.uid) == [uid("feb-28-2025")])
        // The day's own photo first, then the leap day, each in capture order.
        #expect(
            stacks[1].items.map(\.uid) == [uid("feb-28-2024-evening"), uid("leap-2024-morning"), uid("leap-2024-noon")]
        )
        #expect(stacks[2].items.map(\.uid) == [uid("leap-2020")])
        let february28 = vienna.dateInterval(of: .day, for: date(2024, 2, 28))!
        let march1 = vienna.dateInterval(of: .day, for: date(2024, 3, 1))!
        #expect(stacks[1].dayInterval == DateInterval(start: february28.start, end: march1.start))
        // A year without its own February 28 photos still covers February 28 and its leap day.
        #expect(
            stacks[2].dayInterval
                == DateInterval(
                    start: vienna.dateInterval(of: .day, for: date(2020, 2, 28))!.start,
                    end: vienna.dateInterval(of: .day, for: date(2020, 3, 1))!.start))
        #expect(Set(stacks.map(\.id)).count == 3)
    }

    @Test func inALeapYearFebruary28ShowsOnlyFebruary28() {
        let snapshot = TimelineSnapshot(
            orderedItems: sorted([
                item("feb-28-2024", 2024, 2, 28),
                item("leap-2024", 2024, 2, 29),
                item("feb-28-2027", 2027, 2, 28),
            ]))

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2028, 2, 28), calendar: vienna)

        #expect(stacks.map(\.yearsAgo) == [1, 4])
        #expect(stacks.flatMap(\.items).map(\.uid) == [uid("feb-28-2027"), uid("feb-28-2024")])
    }

    @Test func march1NeverShowsLeapDayPhotos() {
        let snapshot = TimelineSnapshot(
            orderedItems: sorted([item("leap-2024", 2024, 2, 29), item("mar-1-2024", 2024, 3, 1)]))

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 3, 1), calendar: vienna)

        #expect(stacks.flatMap(\.items).map(\.uid) == [uid("mar-1-2024")])
    }

    @Test func aLeapDayPhotoOfAnEarlierEraAppearsOnFebruary28OfACommonYear() {
        var calendar = Calendar(identifier: .japanese)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        // 29 February 2016 is Heisei 28; 28 February 2026 is Reiwa 8, a common year.
        let heiseiLeapDay = calendar.date(from: DateComponents(era: 235, year: 28, month: 2, day: 29, hour: 12))!
        let reference = calendar.date(from: DateComponents(era: 236, year: 8, month: 2, day: 28, hour: 12))!
        let snapshot = TimelineSnapshot(orderedItems: [
            PhotoItem(uid: uid("heisei-leap-day"), captureTime: heiseiLeapDay, mediaType: "image/jpeg")
        ])

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: reference, calendar: calendar)

        #expect(stacks.map(\.yearsAgo) == [10])
        #expect(stacks.first?.items.map(\.uid) == [uid("heisei-leap-day")])
    }

    @Test func theCalendarDecidesWhichDaysAShortMonthLacks() throws {
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = TimeZone(identifier: "Europe/Vienna")!
        // Heshvan (month 2) has 29 or 30 days depending on the year. Find a short Heshvan after a long one.
        func heshvanLength(_ year: Int) -> Int {
            let first = hebrew.date(from: DateComponents(year: year, month: 2, day: 1, hour: 12))!
            return hebrew.range(of: .day, in: .month, for: first)!.count
        }
        let years = Array(5770...5800)
        let shortYear = try #require(years.first { heshvanLength($0) == 29 && heshvanLength($0 - 1) == 30 })
        let longYear = shortYear - 1
        let day30 = hebrew.date(from: DateComponents(year: longYear, month: 2, day: 30, hour: 12))!
        let day29 = hebrew.date(from: DateComponents(year: longYear, month: 2, day: 29, hour: 12))!
        let reference = hebrew.date(from: DateComponents(year: shortYear, month: 2, day: 29, hour: 12))!
        // A Gregorian leap day means nothing to this calendar: it stays on its own Hebrew date.
        let gregorianLeapDay = date(2024, 2, 29)
        let snapshot = TimelineSnapshot(
            orderedItems: sorted([
                PhotoItem(uid: uid("day-29"), captureTime: day29, mediaType: "image/jpeg"),
                PhotoItem(uid: uid("day-30"), captureTime: day30, mediaType: "image/jpeg"),
                PhotoItem(uid: uid("gregorian-leap-day"), captureTime: gregorianLeapDay, mediaType: "image/jpeg"),
            ]))

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: reference, calendar: hebrew)
        let onTheGregorianFebruary28 = OnThisDayQuery.stacks(
            in: snapshot, referenceDate: date(2026, 2, 28), calendar: hebrew)

        #expect(stacks.map(\.yearsAgo) == [1])
        #expect(stacks.first?.items.map(\.uid) == [uid("day-29"), uid("day-30")])
        #expect(!onTheGregorianFebruary28.flatMap(\.items).map(\.uid).contains(uid("gregorian-leap-day")))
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
        #expect(stack?.items.filter(\.isVideo).map(\.uid) == [video.uid])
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

    @Test func aPhotoFromTheYearOneEndsTheYearLoopAtItsYear() {
        let calendar = vienna
        let yearOne = calendar.date(from: DateComponents(year: 1, month: 11, day: 28, hour: 12))!
        let snapshot = TimelineSnapshot(orderedItems: [
            PhotoItem(uid: uid("year-one"), captureTime: yearOne, mediaType: "image/jpeg"),
            item("recent", 2025, 11, 28),
        ])

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 11, 28), calendar: calendar)

        #expect(stacks.map(\.yearsAgo) == [1, 2025])
    }

    /// A capture time far in the past, for example a millisecond value stored as seconds, costs one jump over the
    /// empty years, never a walk through them, in every calendar. The search ends and keeps the real memories.
    @Test(arguments: [
        (Calendar.Identifier.gregorian, -1e12), (.gregorian, -3.1e11), (.chinese, -1e12), (.japanese, -1e12),
        (.chinese, -3.1e11), (.japanese, -3.1e11), (.gregorian, -9.2e18), (.hebrew, -3.1e11), (.buddhist, -1e12),
        (.islamicUmmAlQura, -1e12), (.persian, -1e12), (.indian, -1e12), (.coptic, -1e12), (.republicOfChina, -1e12),
    ])
    func aCaptureTimeFarInThePastCostsAFewReads(_ identifier: Calendar.Identifier, seconds: Double) {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        let reference = date(2026, 11, 28)
        let lastYear = calendar.date(byAdding: .year, value: -1, to: reference)!
        let items = [
            PhotoItem(uid: uid("far"), captureTime: Date(timeIntervalSince1970: seconds), mediaType: "image/jpeg"),
            PhotoItem(uid: uid("recent"), captureTime: lastYear, mediaType: "image/jpeg"),
        ]
        let counted = CountingItems(items)

        let stacks = OnThisDayQuery.stacks(in: counted, referenceDate: reference, calendar: calendar)

        #expect(stacks.first?.yearsAgo == 1)
        #expect(stacks.first?.items.map(\.uid) == [uid("recent")])
        #expect(counted.reads.count <= 64, "the search walked through the empty years")
    }

    @Test func theDistantPastEndsTheSearchWithoutAWalk() {
        let calendar = vienna
        let items = [
            PhotoItem(uid: uid("past"), captureTime: .distantPast, mediaType: "image/jpeg"),
            item("recent", 2025, 11, 28),
        ]
        let counted = CountingItems(items)

        let stacks = OnThisDayQuery.stacks(in: counted, referenceDate: date(2026, 11, 28), calendar: calendar)

        #expect(stacks.map(\.yearsAgo) == [1])
        #expect(counted.reads.count <= 64)
    }

    /// Empty years between two memories are skipped, and no year that holds a match is skipped, also a photo taken
    /// exactly at midnight, whose year the jump reaches without the usual one-year lag.
    @Test func theJumpOverEmptyYearsKeepsEveryYearWithAMatch() {
        let calendar = vienna
        let items = sorted([
            item("y1906", 1906, 11, 28), item("y1950-other", 1950, 3, 2), item("y1999", 1999, 11, 28),
            item("y2000", 2000, 11, 28, hour: 0), item("y2025", 2025, 11, 28),
        ])
        let snapshot = TimelineSnapshot(orderedItems: items)

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 11, 28), calendar: calendar)

        #expect(stacks.map(\.yearsAgo) == [1, 26, 27, 120])
    }

    /// The jump lands before a leap day that a common year's February 28 shows, after many empty years.
    @Test func theJumpKeepsALeapDayAfterEmptyYears() {
        let calendar = vienna
        let items = sorted([item("leap-2000", 2000, 2, 29), item("y2024", 2024, 2, 28)])

        let stacks = OnThisDayQuery.stacks(
            in: TimelineSnapshot(orderedItems: items), referenceDate: date(2026, 2, 28), calendar: calendar)

        #expect(stacks.map(\.yearsAgo) == [2, 26])
        #expect(stacks.last?.items.map(\.uid) == [uid("leap-2000")])
    }

    /// The jump counts the years of the Hebrew calendar, with its leap months, and keeps every year with a match.
    @Test func theJumpKeepsEveryYearInTheHebrewCalendar() throws {
        var calendar = Calendar(identifier: .hebrew)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        let reference = date(2026, 11, 28)
        let photos = try [1, 30, 31].map { years in
            let day = try #require(calendar.date(byAdding: .year, value: -years, to: reference))
            return PhotoItem(uid: uid("h\(years)"), captureTime: day, mediaType: "image/jpeg")
        }

        let stacks = OnThisDayQuery.stacks(
            in: TimelineSnapshot(orderedItems: sorted(photos)), referenceDate: reference, calendar: calendar)

        #expect(stacks.map(\.yearsAgo) == [1, 30, 31])
    }

    @Test func anEmptyLibraryHasNoStacks() {
        #expect(
            OnThisDayQuery.stacks(in: TimelineSnapshot(), referenceDate: date(2026, 1, 1), calendar: vienna).isEmpty)
    }

    @Test func aLargeLibraryIsQueriedPerYearWithAFewProbesInsteadOfAScan() {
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

        let stacks = OnThisDayQuery.stacks(in: snapshot, referenceDate: reference, calendar: calendar)

        let expected = items.filter {
            let parts = calendar.dateComponents([.year, .month, .day], from: $0.captureTime)
            return parts.month == 6 && parts.day == 15 && parts.year! < 2026
        }
        #expect(stacks.flatMap(\.items).map(\.uid) == sortedByYearDescending(expected, calendar: calendar))

        // Each year costs two binary searches: their probes grow with log2 of the library, never with its size.
        let counted = CountingItems(items)
        let day = calendar.dateInterval(of: .day, for: date(2025, 6, 15))!
        let range = counted.indices(capturedIn: day.start..<day.end)
        let bound = 2 * (Int(log2(Double(items.count)).rounded(.up)) + 1)
        #expect(Array(items[range]).map(\.uid) == expected.filter { day.contains($0.captureTime) }.map(\.uid))
        #expect(counted.reads.count <= bound)
    }

    // MARK: The next day with memories

    /// A hidden photo never matches; a year whose photos are all hidden produces no stack, and the next memory and
    /// the earlier photos leave hidden photos out, too.
    @Test func hiddenPhotosNeverMatch() {
        let kept = item("kept", 2025, 11, 28, hour: 9)
        let hidden = item("hidden", 2025, 11, 28, hour: 12)
        let hiddenYear = item("hidden-year", 2024, 11, 28)
        let snapshot = TimelineSnapshot(orderedItems: sorted([kept, hidden, hiddenYear]))
        let excluded: Set = [hidden.uid, hiddenYear.uid]

        let stacks = OnThisDayQuery.stacks(
            in: snapshot, referenceDate: date(2026, 11, 28), calendar: vienna, excluding: excluded)

        #expect(stacks.map(\.yearsAgo) == [1])
        #expect(stacks.first?.items.map(\.uid) == [kept.uid])
        #expect(OnThisDayQuery.stacks(in: snapshot, referenceDate: date(2026, 11, 28), calendar: vienna).count == 2)
        let onlyHidden = TimelineSnapshot(orderedItems: [hiddenYear])
        #expect(
            OnThisDayQuery.nextMemoryDay(
                after: date(2026, 11, 20), in: onlyHidden, calendar: vienna, excluding: [hiddenYear.uid]) == nil)
        #expect(
            !OnThisDayQuery.hasPhotoBeforeYear(
                of: date(2026, 11, 20), in: onlyHidden, calendar: vienna, excluding: [hiddenYear.uid]))
        #expect(
            OnThisDayQuery.hasPhotoBeforeYear(
                of: date(2026, 11, 20), in: snapshot, calendar: vienna, excluding: excluded))
    }

    /// On a day without memories the next day with memories is the first later day that has photos from an earlier
    /// year: the day itself, at its start, in the calendar of the query. Today never counts.
    @Test func theNextDayWithMemoriesIsTheFirstLaterDayWithEarlierPhotos() {
        let items = sorted([item("a", 2024, 12, 3), item("b", 2025, 11, 28, hour: 23), item("c", 2023, 12, 10)])
        let next = OnThisDayQuery.nextMemoryDay(
            after: date(2026, 11, 28), in: TimelineSnapshot(orderedItems: items), calendar: vienna)
        #expect(next == vienna.startOfDay(for: date(2026, 12, 3)))
    }

    /// The search crosses into the next year, and a photo from earlier this year is a memory on its day next year.
    @Test func theSearchCrossesTheYearAndCountsThisYearsPhotosNextYear() {
        let january = TimelineSnapshot(orderedItems: [item("a", 2025, 1, 4)])
        #expect(
            OnThisDayQuery.nextMemoryDay(after: date(2026, 12, 30), in: january, calendar: vienna)
                == vienna.startOfDay(for: date(2027, 1, 4)))
        let thisYear = TimelineSnapshot(orderedItems: [item("a", 2026, 10, 1)])
        #expect(
            OnThisDayQuery.nextMemoryDay(after: date(2026, 11, 28), in: thisYear, calendar: vienna)
                == vienna.startOfDay(for: date(2027, 10, 1)))
    }

    /// The day rule stays: a library with only a February 29 shows it on February 28 of a common year and on February
    /// 29 of a leap year.
    @Test func aLeapDayIsTheNextMemoryOnTheDayThatShowsIt() {
        let leap = TimelineSnapshot(orderedItems: [item("leap", 2024, 2, 29)])
        #expect(
            OnThisDayQuery.nextMemoryDay(after: date(2027, 1, 10), in: leap, calendar: vienna)
                == vienna.startOfDay(for: date(2027, 2, 28)))
        #expect(
            OnThisDayQuery.nextMemoryDay(after: date(2028, 1, 10), in: leap, calendar: vienna)
                == vienna.startOfDay(for: date(2028, 2, 29)))
    }

    /// Without a photo from an earlier year there is no next memory: an empty library, or one with only photos dated
    /// after the reference day.
    @Test func withoutEarlierPhotosThereIsNoNextMemory() {
        let empty = TimelineSnapshot()
        #expect(OnThisDayQuery.nextMemoryDay(after: date(2026, 11, 28), in: empty, calendar: vienna) == nil)
        let future = TimelineSnapshot(orderedItems: sorted([item("a", 2028, 3, 1), item("b", 2029, 5, 5)]))
        #expect(OnThisDayQuery.nextMemoryDay(after: date(2026, 11, 28), in: future, calendar: vienna) == nil)
    }

    /// Only a photo from an earlier calendar year than the shown day's counts as an earlier photo. A photo from this
    /// morning, from yesterday or from January of this year does not: it is a memory only from next year on. A photo
    /// from last year does, and a photo after the shown day never does.
    @Test func onlyAPhotoFromAnEarlierYearIsAnEarlierPhoto() {
        let shown = date(2026, 12, 4, hour: 10)
        func hasEarlierYearPhoto(_ photo: PhotoItem) -> Bool {
            OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: TimelineSnapshot(orderedItems: [photo]), calendar: vienna)
        }
        #expect(!OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: TimelineSnapshot(), calendar: vienna))
        #expect(!hasEarlierYearPhoto(item("this-morning", 2026, 12, 4, hour: 8)))
        #expect(!hasEarlierYearPhoto(item("tonight", 2026, 12, 4, hour: 23)))
        #expect(!hasEarlierYearPhoto(item("yesterday", 2026, 12, 3)))
        #expect(!hasEarlierYearPhoto(item("january", 2026, 1, 1, hour: 0)))
        #expect(!hasEarlierYearPhoto(item("tomorrow", 2026, 12, 5, hour: 0)))
        #expect(!hasEarlierYearPhoto(item("next-year", 2027, 12, 4)))
        #expect(hasEarlierYearPhoto(item("december-31", 2025, 12, 31, hour: 23)))
        #expect(hasEarlierYearPhoto(item("last-year", 2025, 12, 4)))
        #expect(hasEarlierYearPhoto(item("long-ago", 2001, 6, 1)))
    }

    /// A photo from this year leaves the library without an earlier photo, and its day is still found for next year
    /// by the search itself.
    @Test func aPhotoFromThisYearIsNoEarlierPhotoButItsDayComesNextYear() {
        let shown = date(2026, 12, 4, hour: 10)
        let thisYear = TimelineSnapshot(orderedItems: [item("yesterday", 2026, 12, 3)])
        #expect(!OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: thisYear, calendar: vienna))
        #expect(
            OnThisDayQuery.nextMemoryDay(after: shown, in: thisYear, calendar: vienna)
                == vienna.startOfDay(for: date(2027, 12, 3)))
    }

    /// The year starts at midnight of the calendar's time zone: the last second before it is an earlier year, midnight
    /// itself is not. The same instant lies in another year in another time zone.
    @Test func theYearBoundaryIsMidnightOfTheCalendarsTimeZone() {
        let shown = date(2026, 6, 15)
        let newYear = vienna.startOfDay(for: date(2026, 1, 1))
        func snapshot(_ capture: Date) -> TimelineSnapshot {
            TimelineSnapshot(orderedItems: [PhotoItem(uid: uid("edge"), captureTime: capture, mediaType: "image/jpeg")])
        }
        #expect(OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: snapshot(newYear - 1), calendar: vienna))
        #expect(!OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: snapshot(newYear), calendar: vienna))

        // 00:30 on 1 January in Vienna is still 31 December, 23:30, in UTC.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let afterViennaMidnight = newYear + 1800
        #expect(!OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: snapshot(afterViennaMidnight), calendar: vienna))
        #expect(OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: snapshot(afterViennaMidnight), calendar: utc))
    }

    /// Across New Year: on 1 January a photo from 31 December is from the earlier year, and on 31 December a photo from
    /// 1 January of last year is, too; the next memory then lies on 1 January of the next year.
    @Test func theDayWrapAtNewYearCountsTheCalendarYear() {
        let lastNight = TimelineSnapshot(orderedItems: [item("last-night", 2025, 12, 31, hour: 23)])
        #expect(OnThisDayQuery.hasPhotoBeforeYear(of: date(2026, 1, 1, hour: 0), in: lastNight, calendar: vienna))
        #expect(
            OnThisDayQuery.nextMemoryDay(after: date(2026, 1, 1, hour: 0), in: lastNight, calendar: vienna)
                == vienna.startOfDay(for: date(2026, 12, 31)))

        let january = TimelineSnapshot(orderedItems: [item("january-1", 2025, 1, 1, hour: 0)])
        let shown = date(2026, 12, 31, hour: 23)
        #expect(OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: january, calendar: vienna))
        #expect(
            OnThisDayQuery.nextMemoryDay(after: shown, in: january, calendar: vienna)
                == vienna.startOfDay(for: date(2027, 1, 1)))

        // Photos of the same day this year stay no earlier photo, shortly after New Year and on New Year's Eve.
        let justNow = TimelineSnapshot(orderedItems: [item("just-now", 2026, 1, 1, hour: 0)])
        #expect(!OnThisDayQuery.hasPhotoBeforeYear(of: date(2026, 1, 1, hour: 23), in: justNow, calendar: vienna))
        let newYearsEve = TimelineSnapshot(orderedItems: [item("eve", 2026, 12, 31, hour: 8)])
        #expect(!OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: newYearsEve, calendar: vienna))
    }

    /// A leap day from an earlier year is an earlier photo, and in a common year its next memory comes on the leap day
    /// of the next leap year.
    @Test func aLeapDayFromAnEarlierYearIsAnEarlierPhoto() {
        let leap = TimelineSnapshot(orderedItems: [item("leap", 2024, 2, 29)])
        let shown = date(2027, 3, 1)
        #expect(OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: leap, calendar: vienna))
        #expect(
            OnThisDayQuery.nextMemoryDay(after: shown, in: leap, calendar: vienna)
                == vienna.startOfDay(for: date(2028, 2, 29)))
        let leapDayItself = TimelineSnapshot(orderedItems: [item("this-leap-day", 2028, 2, 29)])
        #expect(!OnThisDayQuery.hasPhotoBeforeYear(of: date(2028, 3, 1), in: leapDayItself, calendar: vienna))
    }

    /// A lunisolar leap year can put the next memory beyond the search: 5784 is a Hebrew leap year of 383 days, so
    /// Tishrei 1 comes 382 days after Tishrei 2 5784 (17 September 2023). The photo of Tishrei 1 5783 (26 September
    /// 2022) is still an earlier photo.
    @Test func aHebrewLeapYearCanPutTheNextMemoryBeyondTheSearch() throws {
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = TimeZone(identifier: "Europe/Vienna")!
        let shown = date(2023, 9, 17)
        let photo = item("tishrei-1", 2022, 9, 26)
        let nextTishrei1 = date(2024, 10, 3)
        let snapshot = TimelineSnapshot(orderedItems: [photo])
        let shownParts = hebrew.dateComponents([.year, .month, .day], from: shown)
        let photoParts = hebrew.dateComponents([.year, .month, .day], from: photo.captureTime)
        #expect([shownParts.year, shownParts.month, shownParts.day] == [5784, 1, 2])
        #expect([photoParts.year, photoParts.month, photoParts.day] == [5783, 1, 1])
        #expect(
            try #require(vienna.dateComponents([.day], from: shown, to: nextTishrei1).day)
                > OnThisDayQuery.nextMemorySearchDays)
        #expect(!OnThisDayQuery.stacks(in: snapshot, referenceDate: nextTishrei1, calendar: hebrew).isEmpty)

        #expect(OnThisDayQuery.nextMemoryDay(after: shown, in: snapshot, calendar: hebrew) == nil)
        #expect(OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: snapshot, calendar: hebrew))
    }

    /// A photo of a Chinese leap month is no memory in the years without that leap month, so no day of the search
    /// finds it. It is still an earlier photo.
    @Test func aChineseLeapMonthPhotoIsAnEarlierPhotoWithoutANextMemory() {
        var chinese = Calendar(identifier: .chinese)
        chinese.timeZone = TimeZone(identifier: "Europe/Vienna")!
        let shown = date(2024, 5, 1)
        let photo = item("leap-month", 2023, 4, 1)
        let snapshot = TimelineSnapshot(orderedItems: [photo])
        #expect(chinese.dateComponents([.month, .isLeapMonth], from: photo.captureTime).isLeapMonth == true)

        #expect(OnThisDayQuery.nextMemoryDay(after: shown, in: snapshot, calendar: chinese) == nil)
        #expect(OnThisDayQuery.hasPhotoBeforeYear(of: shown, in: snapshot, calendar: chinese))
    }

    /// The search is bounded: at most `nextMemorySearchDays` days, each with the per-day search of a few probes, never
    /// a scan of the library. Here every photo was taken on the day before the reference day, so the search walks
    /// almost a whole year before it finds that day again.
    @Test func theSearchForTheNextMemoryIsBounded() {
        let items = sorted((0..<100).map { index in item("p\(index)", 2025, 11, 27, hour: index % 24) })
        let counted = CountingItems(items)

        let next = OnThisDayQuery.nextMemoryDay(after: date(2026, 11, 28), in: counted, calendar: vienna)

        #expect(next == vienna.startOfDay(for: date(2027, 11, 27)))
        #expect(OnThisDayQuery.nextMemorySearchDays == 366)
        let perDay = 2 * (Int(log2(Double(items.count)).rounded(.up)) + 1)
        #expect(counted.reads.count <= OnThisDayQuery.nextMemorySearchDays * perDay)
    }

    // MARK: Fixtures

    /// The library items behind a collection that counts how many items a search reads.
    ///
    /// A search that does not end would hang the test run: Swift Testing's time limit cannot stop a synchronous loop,
    /// because it waits for the test to return. Past `readLimit` reads the collection therefore records a failure and
    /// answers with an item from the far future, which ends every year search at once. A search that never ends is a
    /// failed test, not a hang.
    private struct CountingItems: RandomAccessCollection {
        final class Reads { var count = 0 }
        static let readLimit = 10_000
        let base: [PhotoItem]
        let reads = Reads()
        init(_ base: [PhotoItem]) { self.base = base }
        var startIndex: Int { base.startIndex }
        var endIndex: Int { base.endIndex }
        subscript(position: Int) -> PhotoItem {
            reads.count += 1
            guard reads.count <= Self.readLimit else {
                if reads.count == Self.readLimit + 1 {
                    Issue.record("the year search did not end within \(Self.readLimit) reads")
                }
                return PhotoItem(uid: base[position].uid, captureTime: .distantFuture, mediaType: "image/jpeg")
            }
            return base[position]
        }
    }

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
