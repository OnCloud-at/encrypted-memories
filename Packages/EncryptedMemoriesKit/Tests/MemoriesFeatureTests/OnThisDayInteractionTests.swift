import CoreGraphics
import Testing

@testable import MemoriesFeature

/// What a drag on the shown card does; a drag on the year's text belongs to the year row's own scroll view.
@Suite struct OnThisDaySwipeTests {
    /// On the thumbnail every horizontal drag changes the photo, at any length: to the left the next one, to the right
    /// the previous one; a diagonal drag up to 45 degrees counts as horizontal.
    @Test(arguments: [
        (CGSize(width: -12, height: 0), OnThisDaySwipe.photo(step: 1)),
        (CGSize(width: -900, height: 40), .photo(step: 1)),
        (CGSize(width: 30, height: -20), .photo(step: -1)),
        (CGSize(width: 2_000, height: 0), .photo(step: -1)),
        (CGSize(width: -100, height: 70), .photo(step: 1)),
    ])
    func aHorizontalDragOnTheThumbnailChangesThePhoto(translation: CGSize, expected: OnThisDaySwipe) {
        #expect(OnThisDaySwipe.action(translation: translation, areaScrolls: false) == expected)
        #expect(OnThisDaySwipe.action(translation: translation, areaScrolls: true) == expected)
    }

    /// Steeper than 45 degrees a drag is vertical: on the card of an area that shows all of its content a long one
    /// changes the photo (up the next one), a short one nothing.
    @Test func aVerticalDragFollowsTheFlickRule() {
        let up = OnThisDaySwipe.action(translation: CGSize(width: 10, height: -50), areaScrolls: false)
        let down = OnThisDaySwipe.action(translation: CGSize(width: -10, height: 50), areaScrolls: false)
        let short = OnThisDaySwipe.action(translation: CGSize(width: 5, height: 20), areaScrolls: false)
        #expect(up == .photo(step: 1))
        #expect(down == .photo(step: -1))
        #expect(short == .none)
        #expect(OnThisDaySwipe.action(translation: .zero, areaScrolls: false) == .none)
        #expect(OnThisDaySwipe.action(translation: .zero, areaScrolls: true) == .none)
    }

    /// One rule decides the axis in both modes: up to 45 degrees off the horizontal the horizontal direction changes
    /// the photo, so a drag down and to the left shows the next photo whether the area is capped or not. Steeper than
    /// 45 degrees the drag is a vertical flick (down: the previous photo) where the area shows all of its content, and
    /// it belongs to the area while the area is capped. The recognizer asks the same rule (`scrollsVertically`), so
    /// the card and the area never both act. The heights put the drags just inside 35 degrees, at 40, at exactly 45,
    /// just beyond 45 and at 60 degrees.
    @Test(arguments: [
        (69.9, true), (83.9, true), (100.0, true), (103.6, false), (173.2, false),
    ])
    func oneRuleDecidesTheAxisWhetherTheAreaIsCappedOrNot(height: Double, sideways: Bool) {
        let drag = CGSize(width: -100, height: height)
        #expect(OnThisDaySwipe.scrollsVertically(drag) == !sideways)
        #expect(OnThisDaySwipe.movesSideways(drag) == sideways)
        #expect(OnThisDaySwipe.action(translation: drag, areaScrolls: true) == (sideways ? .photo(step: 1) : .none))
        #expect(OnThisDaySwipe.action(translation: drag, areaScrolls: false) == .photo(step: sideways ? 1 : -1))
    }

    /// On the Mac a mouse drag never scrolls the area, so a vertical drag on a card flicks the photo in both states of
    /// the area; on iPhone and iPad the capped area takes it.
    @Test func onlyIOSLeavesAVerticalDragToTheCappedArea() {
        #if os(iOS)
            #expect(OnThisDayCardSwipe.areaTakesVerticalDrags(areaScrolls: true))
        #else
            #expect(!OnThisDayCardSwipe.areaTakesVerticalDrags(areaScrolls: true))
        #endif
        #expect(!OnThisDayCardSwipe.areaTakesVerticalDrags(areaScrolls: false))
    }

    /// A card is a thumbnail zone only while at least 60 % of its width shows; the strip of a stack that peeks in at
    /// an edge belongs to the text zone.
    @Test(arguments: [
        (1.0, OnThisDaySwipe.Zone.thumbnail), (0.6, .thumbnail), (0.59, .text), (0.2, .text), (0.0, .text),
    ])
    func onlyAMostlyVisibleCardIsAThumbnailZone(share: Double, expected: OnThisDaySwipe.Zone) {
        #expect(OnThisDaySwipe.zone(cardVisibleShare: share) == expected)
    }

    /// Only a touch on the card, or within its touch slop, starts the card's drag. A touch beside it, in the gap to the
    /// next stack, on the year's text below it or just outside a rounded corner, belongs to the text zone.
    @Test func onlyATouchOnTheCardStartsItsDrag() {
        let side: CGFloat = 148
        let slop = OnThisDayMotion.cardTouchSlop
        #expect(OnThisDaySwipe.startsOnCard(CGPoint(x: 74, y: 74), side: side))
        #expect(OnThisDaySwipe.startsOnCard(CGPoint(x: side + slop - 1, y: 74), side: side))
        #expect(OnThisDaySwipe.startsOnCard(CGPoint(x: 74, y: -slop + 1), side: side))
        #expect(!OnThisDaySwipe.startsOnCard(CGPoint(x: side + slop + 1, y: 74), side: side))
        #expect(!OnThisDaySwipe.startsOnCard(CGPoint(x: side + 31, y: 74), side: side))
        #expect(!OnThisDaySwipe.startsOnCard(CGPoint(x: 74, y: side + 20), side: side))
        #expect(!OnThisDaySwipe.startsOnCard(CGPoint(x: -slop + 1, y: -slop + 1), side: side))
    }

    /// The visible share is the part of the card's width inside the row's visible rectangle.
    @Test func theVisibleShareIsThePartOfTheCardInsideTheRow() {
        let row = CGRect(x: 0, y: 0, width: 402, height: 300)
        let whole = OnThisDaySwipe.visibleShare(of: CGRect(x: 20, y: 0, width: 148, height: 148), in: row)
        let strip = OnThisDaySwipe.visibleShare(of: CGRect(x: 365, y: 0, width: 148, height: 148), in: row)
        let gone = OnThisDaySwipe.visibleShare(of: CGRect(x: 420, y: 0, width: 148, height: 148), in: row)
        #expect(whole == 1)
        #expect(abs(strip - 37.0 / 148.0) < 0.0001)
        #expect(gone == 0)
        #expect(OnThisDaySwipe.zone(cardVisibleShare: strip) == .text)
    }

    /// One measure decides the card's zone and its video: the part of the card inside the row beside what covers it,
    /// and inside the area while it scrolls vertically. Half under a sidebar the card is a strip and its video stops;
    /// half out of the capped area at the top it keeps its zone, and its video stops below half of its area.
    @Test func oneMeasureDecidesTheZoneAndTheVideo() {
        let card = CGRect(x: 0, y: 0, width: 148, height: 148)
        let none = OnThisDayRowInsets()
        let row = CGRect(x: -20, y: -50, width: 402, height: 400)
        let seen = OnThisDayCardVisibility(card: card, row: row, area: nil, insets: none)
        #expect(seen.zone == .thumbnail)
        #expect(seen.keepsVideo)

        let sidebar = OnThisDayRowInsets(leading: 100, trailing: 0)
        let underSidebar = OnThisDayCardVisibility(card: card, row: row, area: nil, insets: sidebar)
        #expect(underSidebar.zone == .text)
        #expect(!underSidebar.keepsVideo)

        let mostlyAbove = OnThisDayCardVisibility(
            card: card, row: row, area: CGRect(x: -20, y: 100, width: 402, height: 300), insets: none)
        #expect(mostlyAbove.zone == .thumbnail)
        #expect(!mostlyAbove.keepsVideo)

        let halfShown = OnThisDayCardVisibility(
            card: card, row: CGRect(x: 74, y: -50, width: 402, height: 400), area: nil, insets: none)
        #expect(halfShown.zone == .text)
        #expect(halfShown.keepsVideo)

        let gone = OnThisDayCardVisibility(
            card: card, row: CGRect(x: 400, y: 0, width: 402, height: 400), area: nil, insets: none)
        #expect(gone.zone == .text)
        #expect(!gone.keepsVideo)
    }
}

/// Only what a person does gives haptic feedback.
@Suite struct OnThisDayHapticTests {
    @Test func aPhotoRequestGivesOneEventOrNone() {
        #expect(OnThisDayHaptic.forPhotoRequest(shown: 1, requested: 2, count: 4) == .cardChanged)
        #expect(OnThisDayHaptic.forPhotoRequest(shown: 1, requested: 0, count: 4) == .cardChanged)
        #expect(OnThisDayHaptic.forPhotoRequest(shown: 3, requested: 4, count: 4) == .reachedStackEnd)
        #expect(OnThisDayHaptic.forPhotoRequest(shown: 0, requested: -1, count: 4) == .reachedStackEnd)
        #expect(OnThisDayHaptic.forPhotoRequest(shown: 2, requested: 2, count: 4) == nil)
    }

    @Test func aScrollOfThePersonThatRestsOnAnotherYearGivesFeedback() {
        #expect(OnThisDayHaptic.forYearsScroll(from: "a", to: "b") == .yearsScrolledToStack)
        #expect(OnThisDayHaptic.forYearsScroll(from: "a", to: "a") == nil)
        #expect(OnThisDayHaptic.forYearsScroll(from: "a", to: nil) == nil)
        // Without a known start, for example a scroll that did not start with a person's touch, nothing plays.
        #expect(OnThisDayHaptic.forYearsScroll(from: nil, to: "b") == nil)
    }
}
