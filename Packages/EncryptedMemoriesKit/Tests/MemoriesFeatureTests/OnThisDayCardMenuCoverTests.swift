import Foundation
import Testing

@testable import MemoriesFeature

@MainActor @Suite struct OnThisDayCardMenuCoverTests {
    @Test func openingCoversTheLibraryUntilTheDismissalAnimationEnds() throws {
        let cover = OnThisDayCardMenuCover()
        let menu = OnThisDayCardMenuCover.Menu(card: UUID(), configuration: NSUUID())
        var completeDismissal: (() -> Void)?

        #expect(!cover.isCovered)
        cover.menuDidOpen(menu)
        #expect(cover.isCovered)
        cover.menuWillEnd(menu) { completeDismissal = $0 }
        #expect(cover.isCovered)

        let complete = try #require(completeDismissal)
        complete()
        #expect(!cover.isCovered)
    }

    @Test func dismissalWithoutAnimationUncoversAtOnce() {
        let cover = OnThisDayCardMenuCover()
        let menu = OnThisDayCardMenuCover.Menu(card: UUID(), configuration: NSUUID())

        cover.menuDidOpen(menu)
        cover.menuWillEnd(menu)
        #expect(!cover.isCovered)
    }

    @Test func lateDismissalCannotUncoverANewerMenuOnTheSameCard() throws {
        let cover = OnThisDayCardMenuCover()
        let card = UUID()
        let first = OnThisDayCardMenuCover.Menu(card: card, configuration: NSUUID())
        let second = OnThisDayCardMenuCover.Menu(card: card, configuration: NSUUID())
        var completeDismissal: (() -> Void)?

        cover.menuDidOpen(first)
        cover.menuWillEnd(first) { completeDismissal = $0 }
        cover.menuDidOpen(second)

        let complete = try #require(completeDismissal)
        complete()
        #expect(cover.isCovered)
    }

    @Test func dismantlingACardOnlyClearsItsOwnMenu() {
        let cover = OnThisDayCardMenuCover()
        let menu = OnThisDayCardMenuCover.Menu(card: UUID(), configuration: NSUUID())

        cover.menuDidOpen(menu)
        cover.cardDidDetach(UUID())
        #expect(cover.isCovered)
        cover.cardDidDetach(menu.card)
        #expect(!cover.isCovered)
    }

    @Test func removingTheAreaClearsItsActiveMenu() {
        let cover = OnThisDayCardMenuCover()

        cover.menuDidOpen(.init(card: UUID(), configuration: NSUUID()))
        cover.areaDidDisappear()
        #expect(!cover.isCovered)
    }
}
