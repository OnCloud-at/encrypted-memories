import CoreGraphics
import Testing

@testable import MemoriesFeature

/// Where a drag starts decides what it does: on a card it changes the photo, on a year's text it scrolls the years.
@Suite struct OnThisDaySwipeTests {
    /// On the thumbnail every horizontal drag changes the photo, at any length: to the left the next one, to the right
    /// the previous one; a diagonal drag up to 35 degrees counts as horizontal.
    @Test(arguments: [
        (CGSize(width: -12, height: 0), OnThisDaySwipe.photo(step: 1)),
        (CGSize(width: -900, height: 40), .photo(step: 1)),
        (CGSize(width: 30, height: -20), .photo(step: -1)),
        (CGSize(width: 2_000, height: 0), .photo(step: -1)),
        (CGSize(width: -100, height: 70), .photo(step: 1)),
    ])
    func aHorizontalDragOnTheThumbnailChangesThePhoto(translation: CGSize, expected: OnThisDaySwipe) {
        #expect(OnThisDaySwipe.action(zone: .thumbnail, translation: translation) == expected)
    }

    /// On the text zone every horizontal drag scrolls the year row, also a diagonal one.
    @Test(arguments: [
        CGSize(width: -12, height: 0), CGSize(width: 600, height: 30), CGSize(width: -100, height: 70),
    ])
    func aHorizontalDragOnTheTextScrollsTheYears(translation: CGSize) {
        #expect(OnThisDaySwipe.action(zone: .text, translation: translation) == .scrollYears)
    }

    /// Steeper than 35 degrees a drag is vertical: on the thumbnail a long one changes the photo (up the next one), a
    /// short one nothing; on the text nothing.
    @Test func aVerticalDragFollowsTheFlickRule() {
        let up = OnThisDaySwipe.action(zone: .thumbnail, translation: CGSize(width: 10, height: -50))
        let down = OnThisDaySwipe.action(zone: .thumbnail, translation: CGSize(width: -10, height: 50))
        let short = OnThisDaySwipe.action(zone: .thumbnail, translation: CGSize(width: 5, height: 20))
        let onText = OnThisDaySwipe.action(zone: .text, translation: CGSize(width: 10, height: -80))
        #expect(up == .photo(step: 1))
        #expect(down == .photo(step: -1))
        #expect(short == .none)
        #expect(onText == .none)
        #expect(OnThisDaySwipe.action(zone: .thumbnail, translation: .zero) == .none)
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

    /// The tolerance sits at 35 degrees off the horizontal.
    @Test func theToleranceIs35Degrees() {
        let inside = CGSize(width: 100, height: 100 * tan(34 * Double.pi / 180))
        let outside = CGSize(width: 100, height: 100 * tan(36 * Double.pi / 180))
        #expect(OnThisDaySwipe.isHorizontal(inside))
        #expect(!OnThisDaySwipe.isHorizontal(outside))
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
        #expect(OnThisDayHaptic.forYearsScroll(from: nil, to: "b") == .yearsScrolledToStack)
    }
}
