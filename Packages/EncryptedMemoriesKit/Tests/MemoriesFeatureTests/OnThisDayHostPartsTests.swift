import CoreGraphics
import Foundation
import GridCore
import PhotosCore
import SwiftUI
import Testing

@testable import MemoriesFeature

@MainActor
@Suite struct OnThisDayInlinePlayerTests {
    @Test func withoutAStreamProviderTheAttemptFailsAtOnce() {
        let player = OnThisDayInlinePlayer()

        player.follow(uid("video"), streamer: nil)

        #expect(player.finishedUID == uid("video"))
        #expect(player.uid == uid("video"))
    }

    /// The provider is read when a video starts, so one that arrives after the area appeared plays.
    @Test func aProviderThatArrivesLaterIsUsedForTheNextVideo() async {
        let player = OnThisDayInlinePlayer()
        player.follow(uid("video"), streamer: nil)
        player.follow(nil, streamer: nil)
        let streamer = WaitingStreamer()

        player.follow(uid("video"), streamer: streamer)

        #expect(player.finishedUID == nil)
        #expect(player.playback.state == .resolving)
        for _ in 0..<100 where await streamer.requests.isEmpty { await Task.yield() }
        #expect(await streamer.requests == [uid("video")])
        player.stop()
        #expect(player.playback.state == .idle)
        #expect(player.uid == nil)
    }

    @Test func theSameVideoKeepsItsAttemptAndAFailedStreamEndsIt() async {
        let player = OnThisDayInlinePlayer()
        let failing = FailingStreamer()

        player.follow(uid("video"), streamer: failing)
        player.follow(uid("video"), streamer: failing)
        for _ in 0..<200 where player.finishedUID == nil { await Task.yield() }

        #expect(player.finishedUID == uid("video"))
        #expect(await failing.requests == 1)
    }
}

@MainActor
@Suite struct OnThisDayRevealHighlightTests {
    /// The ring reads the tile's frame again while it shows, so it stays on the tile when the library scrolls,
    /// resizes or rotates, and it ends once the tile leaves the screen.
    @Test func theRingFollowsTheTileAndEndsWhenTheTileLeaves() async throws {
        let proxy = GridProxy<PhotoUID>()
        let tile = TileFrame(CGRect(x: 10, y: 100, width: 80, height: 80))
        proxy.windowFrameForItem = { _ in tile.frame }
        let highlight = OnThisDayRevealHighlight()

        highlight.mark(uid("photo"), in: proxy)
        #expect(try await eventually { highlight.frame == CGRect(x: 10, y: 100, width: 80, height: 80) })

        tile.frame = CGRect(x: 10, y: 40, width: 80, height: 80)
        #expect(try await eventually { highlight.frame == CGRect(x: 10, y: 40, width: 80, height: 80) })

        tile.frame = nil
        #expect(try await eventually { highlight.frame == nil })
    }

    @Test func clearEndsTheMarkAtOnce() async throws {
        let proxy = GridProxy<PhotoUID>()
        proxy.windowFrameForItem = { _ in CGRect(x: 0, y: 0, width: 10, height: 10) }
        let highlight = OnThisDayRevealHighlight()
        highlight.mark(uid("photo"), in: proxy)
        #expect(try await eventually { highlight.frame != nil })

        highlight.clear()

        #expect(highlight.frame == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(highlight.frame == nil)
    }
}

@MainActor
@Suite struct OnThisDayLibraryPlacementTests {
    @Test func theGridKeepsTheAreaHeightOnlyWhileTheAreaShows() {
        let placement = OnThisDayLibraryPlacement()
        placement.areaHeight = 180

        #expect(placement.gridTopAccessoryHeight(isShown: true) == 180)
        #expect(placement.gridTopAccessoryHeight(isShown: false) == 0)
    }

    @Test func everyRevealAsksTheGridAgainAlsoForTheSamePhoto() {
        let placement = OnThisDayLibraryPlacement()
        let proxy = GridProxy<PhotoUID>()

        placement.reveal(uid("photo"), in: proxy)
        let first = placement.revealSignal
        placement.reveal(uid("photo"), in: proxy)

        #expect(placement.revealUID == uid("photo"))
        #expect(placement.revealSignal == first + 1)
    }
}

// MARK: - Fixtures

private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

@MainActor
private func eventually(
    timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool
) async throws -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: timeout)
    while clock.now < end {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
private final class TileFrame {
    var frame: CGRect?
    init(_ frame: CGRect?) { self.frame = frame }
}

private actor WaitingStreamer: VideoStreamProvider {
    private(set) var requests: [PhotoUID] = []

    func makeStreamingAsset(for uid: PhotoUID) async throws -> StreamingVideoAsset {
        requests.append(uid)
        try await Task.sleep(for: .seconds(60))
        throw CancellationError()
    }
}

private actor FailingStreamer: VideoStreamProvider {
    struct Unavailable: Error {}
    private(set) var requests = 0

    func makeStreamingAsset(for uid: PhotoUID) async throws -> StreamingVideoAsset {
        requests += 1
        throw Unavailable()
    }
}

@Suite struct OnThisDayRowLayoutTests {
    @Test func withoutAFoldTheRowKeepsItsMarginsAndSpacing() {
        let row = OnThisDayRowLayout(regions: .none)
        #expect(row.stackFrameWidth == nil)
        #expect(row.stackWidthLimit == nil)
        #expect(row.spacing == OnThisDayMotion.stackSpacing)
        #expect(row.margin == OnThisDayMotion.rowMargin)
    }

    /// The floating sidebar of the Mac covers the start of the row: the first stack starts beside it, with the row's
    /// own margin, and the row scrolls every stack out from under it. A closed sidebar covers nothing.
    @Test func theFirstStackStartsBesideTheSidebar() {
        let open = OnThisDayRowLayout(regions: .none, insets: OnThisDayRowInsets(leading: 220, trailing: 0))
        let besideSidebar: CGFloat = 220 + OnThisDayMotion.rowMargin
        #expect(open.margin == besideSidebar)
        #expect(open.trailingMargin == OnThisDayMotion.rowMargin)
        #expect(open.spacing == OnThisDayMotion.stackSpacing)
        let closed = OnThisDayRowLayout(regions: .none, insets: OnThisDayRowInsets())
        #expect(closed.margin == OnThisDayMotion.rowMargin)
        // iPhone in landscape: the side insets on both edges.
        let landscape = OnThisDayRowLayout(regions: .none, insets: OnThisDayRowInsets(leading: 62, trailing: 62))
        let trailing: CGFloat = 62 + OnThisDayMotion.rowMargin
        #expect(landscape.trailingMargin == trailing)
    }

    /// A card under the floating sidebar counts only with the part beside it: half under the sidebar it is a strip of
    /// the text zone, so a drag there scrolls the years.
    @Test func aCardUnderTheSidebarCountsOnlyWithThePartBesideIt() {
        let insets = OnThisDayRowInsets(leading: 220, trailing: 0)
        let row = CGRect(x: 0, y: 0, width: 1200, height: 300)
        #expect(insets.uncovered(row) == CGRect(x: 220, y: 0, width: 980, height: 300))
        let half = OnThisDaySwipe.visibleShare(
            of: CGRect(x: 146, y: 0, width: 148, height: 148), in: insets.uncovered(row))
        #expect(half == 0.5)
        #expect(OnThisDaySwipe.zone(cardVisibleShare: half) == .text)
        #expect(OnThisDayRowInsets().uncovered(row) == row)
    }

    /// Beside an inset the parts of a fold are measured from the inset, so each stack still fits its part.
    @Test func acrossAFoldBesideAnInsetEachStackTakesItsPart() {
        let row = OnThisDayRowLayout(
            regions: book(width: 900, fold: CGRect(x: 450, y: 0, width: 24, height: 300)),
            insets: OnThisDayRowInsets(leading: 40, trailing: 0))
        #expect(row.margin == 40)
        #expect(row.stackFrameWidth == 410)
        #expect(row.stackWidthLimit == 410)
        #expect(row.messageWidth == 410)
        // The row can scroll until its last stack rests at the leading edge, beside the inset.
        #expect(row.trailingMargin == 450)
    }

    /// Each stack takes the part before the fold and the gap between two stacks is the fold itself.
    @Test func acrossAFoldEachStackTakesOneHalf() {
        let row = OnThisDayRowLayout(regions: book(width: 844, fold: CGRect(x: 410, y: 0, width: 24, height: 300)))
        #expect(row.stackFrameWidth == 410)
        #expect(row.stackWidthLimit == 410)
        #expect(row.stackAlignment == .center)
        #expect(row.spacing == 24)
        #expect(row.margin == 0)
    }

    /// The parts beside the fold can differ in width. A stack fits the narrower part and starts at the leading edge
    /// of its frame, so the stack after the fold ends inside the row; the gap stays on the fold.
    @Test func unequalPartsKeepEveryStackInsideItsPart() {
        let fold = CGRect(x: 430, y: 0, width: 24, height: 300)
        let narrowAfter = OnThisDayRowLayout(regions: book(width: 844, fold: fold))
        #expect(narrowAfter.stackFrameWidth == 430)
        #expect(narrowAfter.stackWidthLimit == 390)
        #expect(narrowAfter.stackAlignment == .leading)
        #expect(narrowAfter.spacing == 24)
        // The second stack's frame starts after the fold; its content of at most 390 points ends at the row's edge.
        let secondStart = 430 + narrowAfter.spacing
        #expect(secondStart == fold.maxX)
        #expect(secondStart + (narrowAfter.stackWidthLimit ?? 0) <= 844)

        let wideAfter = OnThisDayRowLayout(regions: book(width: 900, fold: fold))
        #expect(wideAfter.stackFrameWidth == 430)
        #expect(wideAfter.stackWidthLimit == 430)
        #expect(wideAfter.stackAlignment == .center)
    }

    /// Every place where the year row comes to rest keeps every stack off the fold, also the last one when the part
    /// after the fold is narrower. The row rests at the leading edge of a stack (view-aligned paging) or at its end.
    @Test(arguments: [844, 900] as [CGFloat], [1, 2, 3, 5])
    func everyRestPositionKeepsEveryStackOffTheFold(width: CGFloat, stacks: Int) {
        let fold = CGRect(x: 430, y: 0, width: 24, height: 300)
        let row = OnThisDayRowLayout(regions: book(width: width, fold: fold))
        let slot = row.stackFrameWidth ?? 0
        let step = slot + row.spacing
        let content = row.margin + CGFloat(stacks) * slot + CGFloat(stacks - 1) * row.spacing + row.trailingMargin
        let end = max(0, content - width)
        let rests = (0..<stacks).map { min(CGFloat($0) * step, end) } + [end]
        for rest in rests {
            for index in 0..<stacks {
                let start = row.margin + CGFloat(index) * step - rest
                let stack = CGRect(x: start, y: 0, width: row.stackWidthLimit ?? slot, height: 10)
                #expect(!stack.intersects(fold), "stack \(index) at rest \(rest) lies across the fold")
            }
        }
    }

    /// The example of a row 844 points wide with the fold at 430 to 454: without room after the last stack the row
    /// came to rest with the second stack at 414, across the fold.
    @Test func theLastStackRestsAtTheLeadingEdge() {
        let row = OnThisDayRowLayout(regions: book(width: 844, fold: CGRect(x: 430, y: 0, width: 24, height: 300)))
        let expected: CGFloat = 414
        #expect(row.trailingMargin == expected)
        let content: CGFloat = 2 * 430 + 24 + row.trailingMargin
        let lastRest: CGFloat = 430 + 24
        #expect(content - 844 == lastRest)
    }

    /// The loading indicator and the "no memories" text take the part before the fold; without a fold the whole row.
    @Test func theMessagesTakeThePartBeforeTheFold() {
        let folded = OnThisDayRowLayout(regions: book(width: 844, fold: CGRect(x: 430, y: 0, width: 24, height: 300)))
        let expected: CGFloat = 430
        #expect(folded.messageWidth == expected)
        #expect(OnThisDayRowLayout(regions: .none).messageWidth == nil)
    }

    /// In tabletop the area ends above the fold, so its cards and controls stay above it; without a fold it takes its
    /// share of the library between its bars.
    @Test func inTabletopTheAreaEndsAboveTheFold() {
        let library = CGSize(width: 900, height: 810)
        let safeArea = EdgeInsets(top: 50, leading: 0, bottom: 40, trailing: 0)
        let open = OnThisDayAreaFrame(unobstructed: library, safeArea: safeArea, foldTop: nil).maxHeight
        let share: CGFloat = 810 * OnThisDayMotion.areaMaxHeightFraction
        #expect(open == share)
        let tabletop = OnThisDayAreaFrame(unobstructed: library, safeArea: safeArea, foldTop: 370).maxHeight
        let aboveFold: CGFloat = 370 - OnThisDayMotion.areaTopPadding
        #expect(tabletop == aboveFold)
        #expect(OnThisDayMotion.areaTopPadding + tabletop <= 370)
    }

    /// One rule places the area on every platform: right below the top bar, so the bar never covers a card, and with
    /// its year row beside the sidebar, each counted once. The rows below start where the area ends: the grid starts
    /// them below the top bar and moves them down by the area's height.
    @Test(arguments: [
        // The Mac with its toolbar and the floating sidebar open, as macOS reports them, and with the sidebar closed.
        (EdgeInsets(top: 52, leading: 220, bottom: 0, trailing: 0), OnThisDayRowInsets(leading: 220, trailing: 0)),
        (EdgeInsets(top: 52, leading: 0, bottom: 0, trailing: 0), OnThisDayRowInsets()),
        // iPhone with its navigation bar and tab bar, and in landscape with the side insets.
        (EdgeInsets(top: 116, leading: 0, bottom: 83, trailing: 0), OnThisDayRowInsets()),
        (EdgeInsets(top: 68, leading: 62, bottom: 69, trailing: 62), OnThisDayRowInsets(leading: 62, trailing: 62)),
    ])
    @MainActor func theAreaSitsBelowTheBarAndItsRowBesideTheSidebar(
        safeArea: EdgeInsets, rowInsets: OnThisDayRowInsets
    ) {
        let frame = OnThisDayAreaFrame(
            unobstructed: CGSize(width: 980, height: 800), safeArea: safeArea, foldTop: nil)
        #expect(frame.top == safeArea.top)
        #expect(frame.rowInsets == rowInsets)

        let placement = OnThisDayLibraryPlacement()
        placement.areaHeight = 180
        let firstRowTop = safeArea.top + placement.gridTopAccessoryHeight(isShown: true)
        #expect(firstRowTop == frame.top + placement.areaHeight)
    }

    /// At the largest text sizes the texts need more room than one half: the stack stays inside its half and the
    /// texts wrap.
    @Test func aStackNeverGrowsWiderThanItsHalf() {
        #expect(OnThisDayRowLayout.stackWidth(side: 148, textWidth: 520, limit: 410) == 410)
        // The card and the two cards behind it, 7 points apart.
        let cards: CGFloat = 148 + 2 * 7 * 2
        #expect(OnThisDayRowLayout.stackWidth(side: 148, textWidth: 120, limit: 410) == cards)
        #expect(OnThisDayRowLayout.stackWidth(side: 148, textWidth: 520, limit: nil) == 520)
    }
}

private func book(width: CGFloat, fold: CGRect) -> ReservedRegionLayout {
    ReservedRegionLayout(
        areas: [ReservedRegionArea(frame: fold, isActive: true, isDivision: true)],
        bounds: CGRect(x: 0, y: 0, width: width, height: 300))
}

@Suite struct OnThisDayCardTextTests {
    /// On February 28 of a common year the stack of a leap year also holds its February 29: VoiceOver names the
    /// photo's own day, not the first day of the stack.
    @Test func aLeapDayPhotoNamesItsOwnDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Vienna"))
        let leapDay = try #require(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29, hour: 12)))
        let stackStart = try #require(calendar.date(from: DateComponents(year: 2024, month: 2, day: 28)))
        let item = PhotoItem(uid: uid("leap"), captureTime: leapDay, mediaType: "image/jpeg")
        var style = Date.FormatStyle.dateTime.day().month(.wide).year()
        style.calendar = calendar
        style.timeZone = calendar.timeZone

        let text = OnThisDayText.card(item, yearsAgo: 2, calendar: calendar)

        #expect(text.hasSuffix(leapDay.formatted(style)))
        #expect(!text.contains(stackStart.formatted(style)))
    }

    /// The next-memories line names the day without its year, and with its year when the day lies in a later calendar
    /// year than the shown day, or when its month and day are on or before those of the shown day: it cannot read as a
    /// past date, as today, or as a day of this year that this year lacks (February 29 on February 28 of a common year).
    @Test func theNextMemoriesLineShowsTheYearForADayOfALaterYearOrOnOrBeforeTodaysMonthAndDay() throws {
        let calendar = try vienna()
        func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
        }
        func line(next: Date, today: Date?) -> (text: String, short: String, long: String) {
            var short = Date.FormatStyle.dateTime.month(.wide).day()
            short.calendar = calendar
            short.timeZone = calendar.timeZone
            return (
                OnThisDayText.nextMemories(on: next, today: today, calendar: calendar), next.formatted(short),
                next.formatted(short.year())
            )
        }
        func expectShort(next: Date, today: Date?, _ note: Comment) {
            let result = line(next: next, today: today)
            let year = String(calendar.component(.year, from: next))
            #expect(result.text.hasSuffix(result.short), note)
            #expect(!result.text.contains(year), note)
        }
        func expectYear(next: Date, today: Date?, _ note: Comment) {
            let result = line(next: next, today: today)
            #expect(result.text.hasSuffix(result.long), note)
        }

        // A day after today in the same year keeps the short date.
        try expectShort(next: day(2026, 12, 3), today: day(2026, 11, 28, hour: 10), "later this year")
        try expectShort(next: day(2026, 12, 5), today: day(2026, 12, 4, hour: 10), "tomorrow")
        // A day on or before today's month and day falls in next year: yesterday, today, and the year wrap.
        expectYear(next: try day(2027, 12, 3), today: try day(2026, 12, 4, hour: 10), "yesterday's date, next year")
        expectYear(next: try day(2027, 12, 4), today: try day(2026, 12, 4, hour: 10), "today's date, next year")
        expectYear(next: try day(2027, 1, 1), today: try day(2026, 12, 31, hour: 23), "New Year")
        try expectShort(next: day(2026, 12, 31), today: day(2026, 12, 30, hour: 23), "the day before New Year's Eve")
        // Leap day: February 29 of the next leap year is on or before March 1; after January 10 it is not.
        // A day of a later year shows its year also when its month and day come after today's: on February 28 of a
        // common year, February 29 is a day of next year, which this year lacks.
        expectYear(next: try day(2028, 2, 29), today: try day(2027, 2, 28, hour: 10), "leap day after February 28")
        expectYear(next: try day(2028, 2, 29), today: try day(2027, 3, 1, hour: 10), "leap day, next year")
        try expectShort(next: day(2028, 2, 29), today: day(2028, 1, 10, hour: 10), "leap day, same year")
        // Without the shown day the year always shows.
        expectYear(next: try day(2026, 12, 3), today: nil, "no shown day")
    }

    /// The shown day's month and day are read in the calendar's time zone: 00:30 on 4 December in Vienna is still 3
    /// December in UTC, and the line treats it as 4 December.
    @Test func theNextMemoriesLineReadsTheShownDayInTheCalendarsTimeZone() throws {
        let calendar = try vienna()
        let today = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 0, minute: 30)))
        let sameDayNextYear = try #require(calendar.date(from: DateComponents(year: 2027, month: 12, day: 4)))
        var withYear = Date.FormatStyle.dateTime.month(.wide).day().year()
        withYear.calendar = calendar
        withYear.timeZone = calendar.timeZone

        let text = OnThisDayText.nextMemories(on: sameDayNextYear, today: today, calendar: calendar)

        #expect(text.hasSuffix(sameDayNextYear.formatted(withYear)))
    }

    private func vienna() throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Vienna"))
        return calendar
    }

    /// The Show Again button of a hidden memory names the day of its memory for VoiceOver.
    @Test func showAgainNamesTheDayOfItsMemory() {
        let photo = OnThisDayHiddenSet.HiddenPhoto(
            uid: uid("hidden"), captureTime: Date(timeIntervalSince1970: 1_700_000_000))

        let label = OnThisDayText.showAgainLabel(photo)

        #expect(label.hasPrefix(OnThisDayText.showAgain))
        #expect(label.hasSuffix(OnThisDayText.hiddenDay(photo.captureTime)))
        #expect(label != OnThisDayText.showAgain)
    }
}
