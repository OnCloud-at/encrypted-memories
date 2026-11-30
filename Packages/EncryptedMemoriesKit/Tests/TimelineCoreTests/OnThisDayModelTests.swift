import Foundation
import MediaByteCache
import MediaFeedCore
import Observation
import PhotosCore
import Testing

@testable import TimelineCore

@MainActor
@Suite struct OnThisDayModelTests {
    // MARK: Content states

    @Test func aHydratingInventoryShowsItsMatchesAsLoadingAndNeverConfirmsAnEmptyDay() {
        let world = World()
        world.model.update(library: world.library([world.item("a", 2025)], authority: .hydrating))
        #expect(world.model.content == .loading(world.model.content.stacks))
        #expect(world.model.content.stacks.count == 1)

        world.model.update(library: world.library([], authority: .cached))
        #expect(world.model.content == .loading([]))
        #expect(!world.model.content.isConfirmedEmpty)

        world.model.update(library: world.library([], authority: .authoritative))
        #expect(world.model.content == .ready([]))
        #expect(world.model.content.isConfirmedEmpty)
    }

    @Test func aLibraryThatCannotLoadIsUnavailableNotEmpty() {
        let world = World()
        world.model.update(library: world.library([], authority: .hydrating, isAvailable: false))
        #expect(world.model.content == .unavailable)
        #expect(!world.model.content.isConfirmedEmpty)
    }

    // MARK: Unseen marker

    @Test func theMarkerShowsForUnseenMatchesOnlyOnceTheInventoryIsAuthoritative() {
        let world = World()
        let items = [world.item("a", 2025), world.item("b", 2024)]
        world.model.update(library: world.library(items, authority: .hydrating))
        #expect(!world.model.hasUnseenMemories)

        world.model.update(library: world.library(items, authority: .authoritative))
        #expect(world.model.hasUnseenMemories)

        world.model.openOnScreen()
        #expect(!world.model.hasUnseenMemories)
        world.model.close()
        #expect(!world.model.hasUnseenMemories)
    }

    @Test func aSeenDayStaysSeenAfterARelaunchUntilANewMatchArrives() {
        let store = InMemorySeenStore()
        let first = World(store: store)
        let a = first.item("a", 2025)
        first.model.update(library: first.library([a], authority: .authoritative))
        first.model.openOnScreen()
        first.model.close()

        let relaunched = World(store: store)
        relaunched.model.update(library: relaunched.library([a], authority: .authoritative))
        #expect(!relaunched.model.hasUnseenMemories)

        let b = relaunched.item("b", 2023)
        relaunched.model.update(library: relaunched.library([a, b], authority: .authoritative))
        #expect(relaunched.model.hasUnseenMemories)
    }

    @Test func aDeletionDoesNotRaiseTheMarkerAgain() {
        let world = World()
        let a = world.item("a", 2025)
        let b = world.item("b", 2024)
        world.model.update(library: world.library([a, b], authority: .authoritative))
        world.model.openOnScreen()
        world.model.close()

        world.model.update(library: world.library([a], authority: .authoritative))
        #expect(!world.model.hasUnseenMemories)
    }

    @Test func anotherAccountAndAnotherDayStartUnseen() {
        let store = InMemorySeenStore()
        let world = World(store: store)
        let a = world.item("a", 2025)
        world.model.update(library: world.library([a], authority: .authoritative))
        world.model.openOnScreen()
        world.model.close()

        let other = World(store: store, account: "other-account")
        other.model.update(library: other.library([a], authority: .authoritative))
        #expect(other.model.hasUnseenMemories)

        world.clock.now = world.date(2026, 11, 29)
        let c = PhotoItem(uid: world.uid("c"), captureTime: world.date(2025, 11, 29), mediaType: "image/jpeg")
        world.model.update(library: world.library([a, c], authority: .authoritative))
        world.model.referenceContextChanged()
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [c.uid])
        #expect(world.model.hasUnseenMemories)
    }

    @Test func theAttentionBounceRunsAtMostOncePerDayAndOnlyForUnseenMatches() {
        let store = InMemorySeenStore()
        let world = World(store: store)
        world.model.update(library: world.library([], authority: .authoritative))
        #expect(!world.model.consumeAttentionBounce())

        world.model.update(library: world.library([world.item("a", 2025)], authority: .authoritative))
        #expect(world.model.consumeAttentionBounce())
        #expect(!world.model.consumeAttentionBounce())

        let relaunched = World(store: store)
        relaunched.model.update(library: relaunched.library([world.item("a", 2025)], authority: .authoritative))
        #expect(relaunched.model.hasUnseenMemories)
        #expect(!relaunched.model.consumeAttentionBounce())
    }

    // MARK: Browsing

    @Test func eachStackKeepsItsOwnCardAndTheCardFollowsItsIdentityThroughUpdates() {
        let world = World()
        let y1 = (0..<4).map { world.item("y1-\($0)", 2025, hour: 8 + $0) }
        let y2 = (0..<2).map { world.item("y2-\($0)", 2024, hour: 8 + $0) }
        world.model.update(library: world.library(y1 + y2, authority: .authoritative))
        world.model.openOnScreen()
        let first = world.model.content.stacks[0]
        let second = world.model.content.stacks[1]

        world.model.showNext(in: first.id)
        world.model.showNext(in: first.id)
        #expect(world.model.position(in: first.id) == OnThisDayPosition(index: 2, count: 4))
        #expect(world.model.position(in: second.id) == OnThisDayPosition(index: 0, count: 2))

        // An earlier photo of the same day arrives while the stack is open; the shown card stays the same photo.
        let earlier = world.item("y1-early", 2025, hour: 6)
        world.model.update(library: world.library([earlier] + y1 + y2, authority: .authoritative))
        #expect(world.model.currentItem(in: first.id)?.uid == y1[2].uid)
        #expect(world.model.position(in: first.id) == OnThisDayPosition(index: 3, count: 5))

        world.model.showNext(in: first.id)
        world.model.showNext(in: first.id)
        #expect(world.model.position(in: first.id)?.index == 4)
        world.model.showPrevious(in: first.id)
        #expect(world.model.currentItem(in: first.id)?.uid == y1[2].uid)
    }

    @Test func deletingTheShownCardMovesToItsNeighbourAndAnEmptiedStackDisappears() {
        let world = World()
        let y1 = (0..<3).map { world.item("y1-\($0)", 2025, hour: 8 + $0) }
        let y2 = [world.item("y2", 2024)]
        world.model.update(library: world.library(y1 + y2, authority: .authoritative))
        world.model.openOnScreen()
        let stackID = world.model.content.stacks[0].id
        world.model.select(index: 2, in: stackID)

        world.model.update(library: world.library([y1[0], y1[1]] + y2, authority: .authoritative))
        #expect(world.model.currentItem(in: stackID)?.uid == y1[1].uid)

        world.model.update(library: world.library([y1[0], y1[1]], authority: .authoritative))
        #expect(world.model.content.stacks.map(\.yearsAgo) == [1])
        #expect(world.model.isExpanded)
    }

    @Test func aDayChangeWhileOpenWaitsUntilTheAreaCloses() {
        let world = World()
        let today = world.item("today", 2025)
        let tomorrow = PhotoItem(
            uid: world.uid("tomorrow"), captureTime: world.date(2025, 11, 29), mediaType: "image/jpeg")
        world.model.update(library: world.library([today, tomorrow], authority: .authoritative))
        world.model.openOnScreen()

        world.clock.now = world.date(2026, 11, 29)
        world.model.referenceContextChanged()
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [today.uid])

        world.model.close()
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [tomorrow.uid])
    }

    // MARK: Playback

    @Test func onlyTheShownVideoPlaysAndPlaybackStopsWhenTheCardTheAreaOrTheSceneChanges() {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("video"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4",
            durationSeconds: 5)
        let photo = world.item("photo", 2025, hour: 9)
        world.model.update(library: world.library([video, photo], authority: .authoritative))
        #expect(!world.model.play(video.uid))

        world.model.openOnScreen()
        let stackID = world.model.content.stacks[0].id
        #expect(!world.model.play(photo.uid))
        #expect(world.model.play(video.uid))
        #expect(world.model.playingUID == video.uid)

        world.model.showNext(in: stackID)
        #expect(world.model.playingUID == nil)

        world.model.showPrevious(in: stackID)
        #expect(world.model.play(video.uid))
        world.model.setLibraryCovered(OnThisDayLibraryCover(sceneIsInactive: true).isCovered)
        #expect(world.model.playingUID == nil)
        world.model.setLibraryCovered(OnThisDayLibraryCover().isCovered)

        #expect(world.model.play(video.uid))
        world.model.close()
        #expect(world.model.playingUID == nil)
    }

    @Test func playbackStopsWhenThePlayingVideoIsDeleted() {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("video"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4")
        let photo = world.item("photo", 2025, hour: 9)
        world.model.update(library: world.library([video, photo], authority: .authoritative))
        world.model.openOnScreen()
        #expect(world.model.play(video.uid))

        world.model.update(library: world.library([photo], authority: .authoritative))
        #expect(world.model.playingUID == nil)
    }

    /// A video that plays to its end returns its card to the photo with Play; a late report of an earlier video
    /// leaves the video that plays now alone.
    @Test func aVideoThatEndsReturnsItsCardToPlay() {
        let world = World()
        let first = PhotoItem(
            uid: world.uid("first"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4")
        let second = PhotoItem(
            uid: world.uid("second"), captureTime: world.date(2024, 11, 28, hour: 8), mediaType: "video/mp4")
        world.model.update(library: world.library([second, first], authority: .authoritative))
        world.model.openOnScreen()
        #expect(world.model.play(first.uid))

        world.model.playbackFinished(first.uid)
        #expect(world.model.playingUID == nil)

        #expect(world.model.play(second.uid))
        world.model.playbackFinished(first.uid)
        #expect(world.model.playingUID == second.uid)
        #expect(world.model.play(first.uid))
        #expect(world.model.playingUID == first.uid)
    }

    /// A complete library without memories today names the next day that has some; it keeps no answer while the
    /// library still loads or while today has memories, and says when the library has no photo from an earlier year.
    @Test func aDayWithoutMemoriesNamesTheNextDayWithMemories() async throws {
        let world = World()
        let december = PhotoItem(
            uid: world.uid("d"), captureTime: world.date(2025, 12, 3), mediaType: "image/jpeg")

        world.model.update(library: world.library([december], authority: .hydrating))
        #expect(world.model.nextMemory == nil)

        world.model.update(library: world.library([december], authority: .authoritative))
        #expect(world.model.content.isConfirmedEmpty)
        await world.model.nextMemorySearch?.value
        #expect(world.model.nextMemory == .day(world.calendar.startOfDay(for: world.date(2026, 12, 3))))

        world.model.update(library: world.library([december, world.item("today", 2025)], authority: .authoritative))
        #expect(world.model.nextMemory == nil)

        world.model.update(library: world.library([], authority: .authoritative))
        #expect(world.model.nextMemory == .noEarlierPhotos)
    }

    /// A library whose photos all lie after the shown day says at once that the memories need an earlier photo: no
    /// search runs, also when the same library arrives again.
    @Test func onlyLaterPhotosMeanNoEarlierPhotos() {
        let world = World()
        let later = (1...6).map { month in
            PhotoItem(uid: world.uid("m\(month)"), captureTime: world.date(2027, month, 12), mediaType: "image/jpeg")
        }
        for _ in 0..<5 {
            world.model.update(library: world.library(later, authority: .authoritative))
            #expect(world.model.nextMemory == .noEarlierPhotos)
            #expect(world.model.nextMemorySearch == nil)
        }
    }

    /// The empty day never swaps its text while a search runs: without an earlier photo the sentence shows with the
    /// empty day, with one the day says "No memories on this day" until the next day arrives, and a newer library of
    /// the same day keeps that answer until its own search answers. Another day starts over.
    @Test func theEmptyDayKeepsItsTextWhileTheSearchRuns() async throws {
        let world = World()
        let gate = SearchGate()
        world.model.findNextMemoryDay = { snapshot, reference, calendar in
            gate.hold()
            return OnThisDayQuery.nextMemoryDay(after: reference, in: snapshot, calendar: calendar)
        }
        let december = PhotoItem(uid: world.uid("d"), captureTime: world.date(2025, 12, 3), mediaType: "image/jpeg")
        let first = PhotoItem(uid: world.uid("f"), captureTime: world.date(2025, 12, 1), mediaType: "image/jpeg")

        world.model.update(library: world.library([], authority: .authoritative))
        #expect(world.model.nextMemory == .noEarlierPhotos)

        world.model.update(library: world.library([december], authority: .authoritative))
        #expect(world.model.nextMemory == .searching)
        gate.release()
        await world.model.nextMemorySearch?.value
        #expect(world.model.nextMemory == .day(world.calendar.startOfDay(for: world.date(2026, 12, 3))))

        world.model.update(library: world.library([first, december], authority: .authoritative))
        #expect(world.model.nextMemory == .day(world.calendar.startOfDay(for: world.date(2026, 12, 3))))
        gate.release()
        await world.model.nextMemorySearch?.value
        #expect(world.model.nextMemory == .day(world.calendar.startOfDay(for: world.date(2026, 12, 1))))

        // Another day starts over.
        world.clock.now = world.date(2026, 11, 29, hour: 10)
        world.model.update(library: world.library([first, december], authority: .authoritative))
        #expect(world.model.nextMemory == .searching)
        gate.release()
        await world.model.nextMemorySearch?.value
        #expect(world.model.nextMemory == .day(world.calendar.startOfDay(for: world.date(2026, 12, 1))))
        #expect(gate.unreleasedSearches == 0)
    }

    /// Only the newest search answers: the search for a replaced library, held until the newer one has answered,
    /// changes nothing when it ends.
    @Test func aNewLibraryReplacesTheSearchForTheEarlierOne() async throws {
        let world = World()
        let gate = SearchGate()
        world.model.findNextMemoryDay = { snapshot, reference, calendar in
            if snapshot.items.count == 1 { gate.hold() }
            return OnThisDayQuery.nextMemoryDay(after: reference, in: snapshot, calendar: calendar)
        }
        let early = PhotoItem(uid: world.uid("e"), captureTime: world.date(2025, 12, 1), mediaType: "image/jpeg")
        let late = PhotoItem(uid: world.uid("l"), captureTime: world.date(2025, 12, 20), mediaType: "image/jpeg")
        let firstDecember = OnThisDayNextMemory.day(world.calendar.startOfDay(for: world.date(2026, 12, 1)))

        world.model.update(library: world.library([late], authority: .authoritative))
        let replaced = try #require(world.model.nextMemorySearch)
        world.model.update(library: world.library([early, late], authority: .authoritative))
        let newest = try #require(world.model.nextMemorySearch)
        await newest.value
        #expect(world.model.nextMemory == firstDecember)

        gate.release()
        await replaced.value
        #expect(world.model.nextMemory == firstDecember)
        #expect(gate.unreleasedSearches == 0)
    }

    /// An earlier photo whose next memory lies beyond the search shows only "No memories on this day", never the
    /// sentence about earlier photos. Hebrew: Tishrei 2 5784 is 382 days before the next Tishrei 1 of the photo from
    /// Tishrei 1 5783. Chinese: the photo is from leap month 2 of 2023, which the next years lack.
    @Test(arguments: [Calendar.Identifier.hebrew, .chinese])
    func anEarlierPhotoBeyondTheSearchShowsNoNextDay(_ identifier: Calendar.Identifier) async throws {
        let world = World(shownCalendar: identifier)
        let isHebrew = identifier == .hebrew
        world.clock.now = isHebrew ? world.date(2023, 9, 17, hour: 10) : world.date(2024, 5, 1, hour: 10)
        let photo = PhotoItem(
            uid: world.uid("p"), captureTime: isHebrew ? world.date(2022, 9, 26) : world.date(2023, 4, 1),
            mediaType: "image/jpeg")

        world.model.update(library: world.library([photo], authority: .authoritative))
        #expect(world.model.content.isConfirmedEmpty)
        #expect(world.model.nextMemory == .searching)
        await world.model.nextMemorySearch?.value
        #expect(world.model.nextMemory == .beyondSearch)
    }

    /// A model that goes away cancels its search.
    @Test func aModelThatGoesAwayCancelsItsSearch() async throws {
        let world = World()
        let gate = SearchGate()
        var model: OnThisDayModel? = world.makeModel(account: "other")
        model?.findNextMemoryDay = { snapshot, reference, calendar in
            gate.hold()
            return OnThisDayQuery.nextMemoryDay(after: reference, in: snapshot, calendar: calendar)
        }
        let december = PhotoItem(uid: world.uid("d"), captureTime: world.date(2025, 12, 3), mediaType: "image/jpeg")
        model?.update(library: world.library([december], authority: .authoritative))
        let search = try #require(model?.nextMemorySearch)

        model = nil
        gate.release()
        await search.value
        #expect(gate.cancelledSearches == 1)
        #expect(gate.unreleasedSearches == 0)
    }

    /// A card that shows less than half of itself cannot start its video; once it shows again, Play starts it. A new
    /// account or library forgets what was out of view.
    @Test func aCardThatShowsTooLittleCannotStartItsVideo() throws {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("v"), captureTime: world.date(2025, 11, 28), mediaType: "video/quicktime")
        world.model.update(library: world.library([video], authority: .authoritative))
        world.model.openOnScreen()
        let stack = try #require(world.model.content.stacks.first)

        world.model.cardVisibilityChanged(in: stack.id, isVisible: false)
        #expect(!world.model.canPlay(in: stack.id))
        #expect(!world.model.play(video.uid))
        #expect(world.model.playingUID == nil)

        world.model.cardVisibilityChanged(in: stack.id, isVisible: true)
        #expect(world.model.canPlay(in: stack.id))
        #expect(world.model.play(video.uid))

        world.model.cardVisibilityChanged(in: stack.id, isVisible: false)
        #expect(world.model.playingUID == nil)
        world.model.reset()
        #expect(world.model.canPlay(in: stack.id))
    }

    /// The area adds what only it knows to the host's cover: the app lock or the privacy cover, and the context menu
    /// of one of its cards. Each covers the library on its own and keeps what the host reported.
    @Test func theAreaAddsTheAppLockAndTheMenuOfACardToTheHostsCover() {
        let none = OnThisDayLibraryCover()
        #expect(!none.adding(protectedCoverShows: false, cardMenuShows: false).isCovered)
        #expect(none.adding(protectedCoverShows: false, cardMenuShows: true).menuShows)
        #expect(none.adding(protectedCoverShows: false, cardMenuShows: true).isCovered)
        #expect(none.adding(protectedCoverShows: true, cardMenuShows: false).protectedCoverShows)
        let host = OnThisDayLibraryCover(viewerShows: true, menuShows: true)
        #expect(host.adding(protectedCoverShows: false, cardMenuShows: false) == host)
    }

    /// Each thing that covers the library is enough on its own; nothing covers it without one.
    @Test(arguments: [
        OnThisDayLibraryCover(viewerShows: true), OnThisDayLibraryCover(presentationShows: true),
        OnThisDayLibraryCover(menuShows: true), OnThisDayLibraryCover(protectedCoverShows: true),
        OnThisDayLibraryCover(sceneIsInactive: true), OnThisDayLibraryCover(libraryIsHidden: true),
    ])
    func everyCoverTermStopsTheCardVideo(_ cover: OnThisDayLibraryCover) {
        #expect(!OnThisDayLibraryCover().isCovered)
        #expect(cover.isCovered)
        let world = World()
        let video = PhotoItem(
            uid: world.uid("video"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4")
        world.model.update(library: world.library([video], authority: .authoritative))
        world.model.openOnScreen()
        #expect(world.model.play(video.uid))

        world.model.setLibraryCovered(cover.isCovered)

        #expect(world.model.playingUID == nil)
        #expect(!world.model.play(video.uid))
    }

    /// A card that scrolls out of the visible year row stops its video; a card that scrolls into view starts nothing,
    /// and another stack's card leaves the video alone.
    @Test func aCardThatScrollsOutOfViewStopsItsVideo() throws {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("video"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4")
        let other = world.item("other", 2024)
        world.model.update(library: world.library([other, video], authority: .authoritative))
        world.model.openOnScreen()
        let stacks = world.model.content.stacks
        let videoStack = try #require(stacks.first { $0.items.contains { $0.uid == video.uid } }).id
        let otherStack = try #require(stacks.first { $0.items.contains { $0.uid == other.uid } }).id
        #expect(world.model.play(video.uid))

        world.model.cardVisibilityChanged(in: otherStack, isVisible: false)
        #expect(world.model.playingUID == video.uid)
        world.model.cardVisibilityChanged(in: videoStack, isVisible: true)
        #expect(world.model.playingUID == video.uid)
        world.model.cardVisibilityChanged(in: videoStack, isVisible: false)
        #expect(world.model.playingUID == nil)
        world.model.cardVisibilityChanged(in: videoStack, isVisible: true)
        #expect(world.model.playingUID == nil)
    }

    /// The viewer opens on the third card of a stack and closes: the stack still shows the third card.
    @Test func aStackKeepsItsCardWhileTheViewerOpensAndCloses() throws {
        let world = World()
        let items = (0..<4).map { world.item("p\($0)", 2025, hour: 8 + $0) }
        world.model.update(library: world.library(items, authority: .authoritative))
        world.model.openOnScreen()
        let stack = try #require(world.model.content.stacks.first).id
        world.model.select(index: 2, in: stack)
        let shown = try #require(world.model.currentItem(in: stack))

        _ = world.model.viewerRequest(for: shown.uid, in: stack)
        world.model.presentationChanged(isPresented: false)
        world.model.presentationChanged(isPresented: true)
        world.model.update(library: world.library(items, authority: .authoritative))

        #expect(world.model.position(in: stack) == OnThisDayPosition(index: 2, count: 4))
        #expect(world.model.currentItem(in: stack)?.uid == shown.uid)
    }

    /// Two windows never play two card videos at once: a card video that starts in one window stops the other.
    @Test func aCardVideoThatStartsInOneWindowStopsTheOtherWindow() {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("video"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4")
        let other = world.makeModel(account: "account")
        for model in [world.model, other] {
            model.update(library: world.library([video], authority: .authoritative))
            model.openOnScreen()
        }
        #expect(world.model.play(video.uid))

        #expect(other.play(video.uid))

        #expect(world.model.playingUID == nil)
        #expect(other.playingUID == video.uid)
    }

    /// Each sync step of the library feeds the model again. An unchanged result changes no observed value, so the
    /// calendar control and the area do not draw again. The Observable macro compares Equatable values itself.
    @Test func anUnchangedLibraryChangesNoObservedValue() {
        let world = World()
        let items = [world.item("a", 2025), world.item("b", 2024)]
        world.model.update(library: world.library(items, authority: .authoritative))
        #expect(world.model.hasUnseenMemories)
        let changes = ChangeCounter()
        withObservationTracking {
            _ = world.model.content
            _ = world.model.hasUnseenMemories
        } onChange: {
            changes.count += 1
        }

        world.model.update(library: world.library(items, authority: .authoritative))

        #expect(changes.count == 0)
    }

    // MARK: Show in Library

    @Test func revealClosesTheAreaForAPhotoThatIsStillInTheLibrary() {
        let world = World()
        let a = world.item("a", 2025)
        world.model.update(library: world.library([a], authority: .authoritative))
        world.model.openOnScreen()

        #expect(world.model.reveal(a.uid) == .reveal(a.uid))
        #expect(!world.model.isExpanded)
    }

    @Test func revealOfAPhotoThatLeftTheLibraryKeepsTheAreaOpenAndReportsIt() {
        let world = World()
        let a = world.item("a", 2025)
        let b = world.item("b", 2025, hour: 13)
        world.model.update(library: world.library([a, b], authority: .authoritative))
        world.model.openOnScreen()
        world.model.update(library: world.library([b], authority: .authoritative))

        #expect(world.model.reveal(a.uid) == .targetUnavailable)
        #expect(world.model.isExpanded)
    }

    // MARK: Library model

    #if DEBUG
        @Test func followingTheLibraryModelPicksUpItsInstalledWholeLibrary() async throws {
            let world = World()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
            let timeline = TimelineViewModel(repository: EmptyRepository(), feed: feed)
            world.model.follow(timeline)
            #expect(world.model.content == .loading([]))

            let a = world.item("a", 2025)
            timeline.installIsolatedWholeLibraryForTesting([
                TimelineSection(id: "s", date: a.captureTime, title: "", items: [a])
            ])
            for _ in 0..<50 where world.model.content.stacks.isEmpty { await Task.yield() }

            #expect(world.model.content == .ready(world.model.content.stacks))
            #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [a.uid])
            #expect(world.model.hasUnseenMemories)
            await feed.stopPrefetch()
        }

        @Test func theAccountBindingKeepsOneModelPerAccountAndFollowsOnlyTheShownLibrary() async throws {
            let world = World()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
            let first = TimelineViewModel(repository: EmptyRepository(), feed: feed)
            let second = TimelineViewModel(repository: EmptyRepository(), feed: feed)
            var made: [String] = []
            let binding = OnThisDayAccountBinding { account in
                made.append(account.id)
                return world.makeModel(account: account.id)
            }
            let a = World.account("a")
            let b = World.account("b")
            let early = world.item("early", 2023)
            first.installIsolatedWholeLibraryForTesting([
                TimelineSection(id: "s", date: early.captureTime, title: "", items: [early])
            ])

            binding.follow(timeline: first, account: a)
            let model = try #require(binding.model)
            for _ in 0..<50 where model.content.stacks.isEmpty { await Task.yield() }
            model.openOnScreen()
            binding.follow(timeline: first, account: a)
            #expect(binding.model === model)
            #expect(model.isExpanded)
            #expect(made == ["a"])

            // The library is retired: nothing shows until a library model follows again, also the same one.
            binding.follow(timeline: nil, account: a)
            #expect(binding.model === model)
            #expect(model.content == .unavailable)
            #expect(!model.isExpanded)

            binding.follow(timeline: first, account: a)
            for _ in 0..<50 where model.content.stacks.isEmpty { await Task.yield() }
            #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [early.uid])
            binding.follow(timeline: nil, account: a)

            binding.follow(timeline: second, account: a)
            let shown = world.item("shown", 2025)
            second.installIsolatedWholeLibraryForTesting([
                TimelineSection(id: "s", date: shown.captureTime, title: "", items: [shown])
            ])
            for _ in 0..<50 where model.content.stacks.isEmpty { await Task.yield() }
            #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [shown.uid])
            // The retired library no longer feeds the model.
            let retired = world.item("retired", 2024)
            first.installIsolatedWholeLibraryForTesting([
                TimelineSection(id: "s", date: retired.captureTime, title: "", items: [retired])
            ])
            for _ in 0..<20 { await Task.yield() }
            #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [shown.uid])

            // Another account starts a new model; the old one forgets what it showed.
            binding.follow(timeline: second, account: b)
            #expect(binding.model !== model)
            #expect(model.content == .unavailable)
            #expect(made == ["a", "b"])

            // Sign-out ends the model.
            binding.follow(timeline: second, account: nil)
            #expect(binding.model == nil)
            #expect(
                OnThisDayAccountBinding.inputID(timeline: second, account: a)
                    != OnThisDayAccountBinding.inputID(timeline: first, account: a))
            #expect(
                OnThisDayAccountBinding.inputID(timeline: second, account: a)
                    != OnThisDayAccountBinding.inputID(timeline: second, account: b))
            await feed.stopPrefetch()
        }

        /// Two windows of one account: each keeps its own open area and cards, and a memory seen in one window
        /// clears the marker of the other.
        @Test func twoWindowsOfOneAccountKeepTheirOwnAreaAndShareTheSeenRecord() async throws {
            let world = World()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
            let timeline = TimelineViewModel(repository: EmptyRepository(), feed: feed)
            let memories = [world.item("m0", 2025), world.item("m1", 2025, hour: 13)]
            timeline.installIsolatedWholeLibraryForTesting([
                TimelineSection(id: "s", date: memories[0].captureTime, title: "", items: memories)
            ])
            LibraryDatabaseLocation.prepareAccountDirectory(uid: "a", in: directory)
            let account = OnThisDayAccount.sealed(uid: "a", keyPassword: "key", libraryBaseDirectory: directory)
            let make: (OnThisDayAccount) -> OnThisDayModel = {
                world.makeModel(account: $0.id, seenStore: $0.makeSeenStore())
            }
            let left = OnThisDayAccountBinding(makeModel: make)
            let right = OnThisDayAccountBinding(makeModel: make)
            left.follow(timeline: timeline, account: account)
            right.follow(timeline: timeline, account: account)
            let leftModel = try #require(left.model)
            let rightModel = try #require(right.model)
            for _ in 0..<50 where leftModel.content.stacks.isEmpty || rightModel.content.stacks.isEmpty {
                await Task.yield()
            }
            for _ in 0..<50 where !leftModel.hasUnseenMemories || !rightModel.hasUnseenMemories {
                await Task.yield()
            }
            #expect(leftModel.hasUnseenMemories)
            #expect(rightModel.hasUnseenMemories)

            leftModel.openOnScreen()
            let stackID = try #require(leftModel.content.stacks.first?.id)
            leftModel.showNext(in: stackID)

            #expect(leftModel.isExpanded)
            #expect(!rightModel.isExpanded)
            #expect(leftModel.position(in: stackID)?.index == 1)
            #expect(rightModel.position(in: stackID)?.index == 0)
            #expect(!leftModel.hasUnseenMemories)
            #expect(!rightModel.hasUnseenMemories, "the seen record of the account reaches every window")
            await feed.stopPrefetch()
        }
    #endif

    // MARK: Viewer, presentation and notices

    @Test func openingTheViewerStopsInlinePlaybackFirst() throws {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("video"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4",
            durationSeconds: 5)
        let photo = world.item("photo", 2025, hour: 9)
        world.model.update(library: world.library([video, photo], authority: .authoritative))
        world.model.openOnScreen()
        let stackID = world.model.content.stacks[0].id
        #expect(world.model.play(video.uid))

        let request = try #require(world.model.viewerRequest(for: video.uid, in: stackID))

        #expect(world.model.playingUID == nil)
        #expect(request.item.uid == video.uid)
        #expect(request.items.map(\.uid) == [video.uid, photo.uid])
        #expect(world.model.isExpanded)
        #expect(world.model.viewerRequest(for: world.uid("unknown"), in: stackID) == nil)
    }

    @Test func memoriesCountAsSeenOnlyWhileAHostShowsTheArea() {
        let world = World()
        let a = world.item("a", 2025)
        world.model.update(library: world.library([a], authority: .authoritative))

        // A link opened the area while the host could not show it.
        world.model.open()
        #expect(world.model.hasUnseenMemories)
        world.model.update(library: world.library([a, world.item("b", 2024)], authority: .authoritative))
        #expect(world.model.hasUnseenMemories)

        world.model.presentationChanged(isPresented: true)
        #expect(!world.model.hasUnseenMemories)

        world.model.presentationChanged(isPresented: false)
        world.model.update(
            library: world.library([a, world.item("b", 2024), world.item("c", 2023)], authority: .authoritative))
        #expect(world.model.hasUnseenMemories)
    }

    /// The account directory is gone, so nothing can be saved: the marker stays cleared and the bounce does not come
    /// back while this model lives.
    @Test func aFailedSaveKeepsTheMarkerSettledAndTheBounceOnce() {
        let store = InMemorySeenStore()
        store.failsToSave = true
        let world = World(store: store)
        world.model.update(library: world.library([world.item("a", 2025)], authority: .authoritative))
        #expect(world.model.hasUnseenMemories)

        #expect(world.model.consumeAttentionBounce())
        #expect(!world.model.consumeAttentionBounce())
        world.model.openOnScreen()
        #expect(!world.model.hasUnseenMemories)

        world.model.update(library: world.library([world.item("a", 2025)], authority: .authoritative))
        #expect(!world.model.hasUnseenMemories)
        #expect(!world.model.consumeAttentionBounce())
    }

    /// A stored record that cannot be read is never taken for no record: nothing is written over it, the marker and
    /// the bounce settle in memory, and the next use reads again and keeps what the file held.
    @Test func aFailedReadNeverWritesOverTheStoredRecord() {
        let store = InMemorySeenStore()
        let world = World(store: store)
        let a = world.item("a", 2025)
        let b = world.item("b", 2024)
        let dayID = OnThisDayModel.dayID(for: world.clock.now, calendar: world.calendar)
        let stored = OnThisDaySeenRecord(dayID: dayID, seenUIDs: [a.uid])
        store.records["account"] = stored
        store.failsToRead = true
        world.model.update(library: world.library([a, b], authority: .authoritative))

        #expect(world.model.consumeAttentionBounce())
        world.model.openOnScreen()

        #expect(store.saves == 0)
        #expect(store.records["account"] == stored)
        #expect(!world.model.hasUnseenMemories)
        #expect(!world.model.consumeAttentionBounce())

        // The file can be read again when the app returns to the foreground: what the window kept reaches the store,
        // so another window or the next launch does not show a and b as new again.
        store.failsToRead = false
        world.model.sceneDidBecomeActive()
        #expect(store.saves == 1)
        #expect(store.records["account"]?.seenUIDs == [a.uid, b.uid])
        #expect(store.records["account"]?.attentionDayID == dayID)
    }

    /// The seen record lives in the account directory below the library base directory that the host passes, the
    /// directory of the account's library.
    @Test func theSeenRecordLivesInTheAccountsLibraryDirectory() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: "a", in: base)
        let account = OnThisDayAccount.sealed(uid: "a", keyPassword: "key", libraryBaseDirectory: base)

        #expect(account.makeSeenStore().save(OnThisDaySeenRecord(dayID: "d"), forAccount: "a"))

        #expect(directory == LibraryDatabaseLocation.accountDirectory(uid: "a", in: base))
        let file = directory.appendingPathComponent(OnThisDaySealedSeenStore.fileName)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    /// A window that keeps its area open across midnight still shows yesterday. It never saves that day over the
    /// record that another window keeps for today.
    @Test func aWindowOnAnEndedDayDoesNotReplaceTodaysRecord() {
        let store = InMemorySeenStore()
        let world = World(store: store)
        let a = world.item("a", 2025)
        let tomorrow = PhotoItem(
            uid: world.uid("tomorrow"), captureTime: world.date(2025, 11, 29), mediaType: "image/jpeg")
        world.model.update(library: world.library([a, tomorrow], authority: .authoritative))
        world.model.openOnScreen()

        world.clock.now = world.date(2026, 11, 29, hour: 10)
        let other = world.makeModel(account: "account", seenStore: store)
        other.update(library: world.library([a, tomorrow], authority: .authoritative))
        #expect(other.consumeAttentionBounce())
        let today = store.record(forAccount: "account")

        // New photos reach the window that still shows yesterday.
        world.model.update(
            library: world.library([a, world.item("a2", 2024), tomorrow], authority: .authoritative))

        #expect(store.record(forAccount: "account") == today)
        #expect(!other.consumeAttentionBounce())
    }

    /// The app returns in another time zone on the same date: the stacks follow the new zone's day.
    @Test func aTimeZoneChangeOnReturnRefreshesTheStacks() {
        final class Zone {
            var calendar: Calendar
            init(calendar: Calendar) { self.calendar = calendar }
        }
        func calendar(_ identifier: String) -> Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: identifier)!
            return calendar
        }
        let zone = Zone(calendar: calendar("Europe/Vienna"))
        // 28 November 2026, 10:00 in Vienna and 18:00 in Tokyo.
        let now = zone.calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 10))!
        let model = OnThisDayModel(
            accountID: "account", seenStore: InMemorySeenStore(), now: { now }, calendar: { zone.calendar },
            observesSystemChanges: false)
        // 23:30 on 27 November 2025 in Vienna is already 28 November in Tokyo.
        let late = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "late"),
            captureTime: zone.calendar.date(
                from: DateComponents(year: 2025, month: 11, day: 27, hour: 23, minute: 30))!,
            mediaType: "image/jpeg")
        model.update(
            library: OnThisDayLibrary(
                snapshot: TimelineSnapshot(orderedItems: [late]), authority: .authoritative, isAvailable: true))
        #expect(model.content.stacks.isEmpty)

        zone.calendar = calendar("Asia/Tokyo")
        model.sceneDidBecomeActive()

        #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [late.uid])
    }

    @Test func aTimeZoneChangeWhileOpenKeepsTheDayAndItsCalendarUntilTheAreaCloses() {
        final class Zone {
            var calendar: Calendar
            init(calendar: Calendar) { self.calendar = calendar }
        }
        func calendar(_ identifier: String) -> Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: identifier)!
            return calendar
        }
        let vienna = calendar("Europe/Vienna")
        let zone = Zone(calendar: vienna)
        // 23:30 on 28 November in Vienna is 07:30 on 29 November in Tokyo.
        let now = vienna.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 23, minute: 30))!
        let model = OnThisDayModel(
            accountID: "account", seenStore: InMemorySeenStore(), now: { now }, calendar: { zone.calendar },
            observesSystemChanges: false)
        let november28 = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "28"),
            captureTime: vienna.date(from: DateComponents(year: 2025, month: 11, day: 28, hour: 12))!,
            mediaType: "image/jpeg")
        let november29 = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "29"),
            captureTime: calendar("Asia/Tokyo").date(from: DateComponents(year: 2025, month: 11, day: 29, hour: 12))!,
            mediaType: "image/jpeg")
        let library = OnThisDayLibrary(
            snapshot: TimelineSnapshot(orderedItems: [november28, november29]), authority: .authoritative)
        model.update(library: library)
        model.open()

        zone.calendar = calendar("Asia/Tokyo")
        model.referenceContextChanged()
        model.update(library: library)
        #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [november28.uid])

        model.close()
        #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [november29.uid])
    }

    @Test func aNewNoticeKeepsShowingWhenTheEarlierNoticeEnds() {
        let world = World()
        let a = world.item("a", 2025)
        world.model.update(library: world.library([a], authority: .authoritative))
        world.model.openOnScreen()

        #expect(world.model.reveal(world.uid("gone")) == .targetUnavailable)
        let first = world.model.targetUnavailableNotice
        #expect(world.model.reveal(world.uid("gone")) == .targetUnavailable)
        let second = world.model.targetUnavailableNotice

        world.model.hideTargetUnavailable(notice: first)
        #expect(world.model.showsTargetUnavailable)
        world.model.hideTargetUnavailable(notice: second)
        #expect(!world.model.showsTargetUnavailable)
    }

    /// The photo is still in the library: no text may claim that it is gone. The area closes and the library keeps
    /// its place.
    @Test func aPhotoTheGridCannotPlaceClosesTheAreaSilently() {
        let world = World()
        let a = world.item("a", 2025)
        world.model.update(library: world.library([a], authority: .authoritative))
        world.model.openOnScreen()
        let notices = world.model.targetUnavailableNotice

        #expect(world.model.reveal(a.uid, gridHoldsItem: false) == .notPlaceable)

        #expect(!world.model.isExpanded)
        #expect(!world.model.showsTargetUnavailable)
        #expect(world.model.targetUnavailableNotice == notices)
    }

    @Test func onlyAPhotoThatLeftTheLibraryShowsTheNotice() {
        let world = World()
        let a = world.item("a", 2025)
        let b = world.item("b", 2025, hour: 13)
        world.model.update(library: world.library([a, b], authority: .authoritative))
        world.model.openOnScreen()
        world.model.update(library: world.library([b], authority: .authoritative))

        // Also when the grid could not place it: the photo left the library, and the notice says so.
        #expect(world.model.reveal(a.uid, gridHoldsItem: false) == .targetUnavailable)

        #expect(world.model.isExpanded)
        #expect(world.model.showsTargetUnavailable)
    }

    @Test func withoutALibraryTheAreaDoesNotOpen() {
        let world = World()
        world.model.open()
        #expect(!world.model.isExpanded)

        world.model.update(
            library: world.library([world.item("a", 2025)], authority: .authoritative, isAvailable: false))
        world.model.open()
        #expect(!world.model.isExpanded)

        world.model.update(library: world.library([world.item("a", 2025)], authority: .authoritative))
        world.model.open()
        #expect(world.model.isExpanded)
    }

    /// The area's open state belongs to one launch: a new launch of the same account, with the same seen memories,
    /// starts with the area closed, even when the area was open when the app quit.
    @Test func aNewLaunchStartsWithTheAreaClosed() {
        let store = InMemorySeenStore()
        let world = World(store: store)
        let library = world.library([world.item("a", 2025)], authority: .authoritative)
        world.model.update(library: library)
        world.model.openOnScreen()
        #expect(world.model.isExpanded)

        let relaunched = world.makeModel(account: "account", seenStore: store)
        relaunched.update(library: library)
        #expect(!relaunched.isExpanded)
    }

    /// The viewer from any path, a sheet, Settings or the app lock covers the library: inline playback stops and
    /// cannot start until the library shows again.
    @Test func aCoveredLibraryStopsInlinePlaybackAndRefusesPlay() {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("v"), captureTime: world.date(2025, 11, 28), mediaType: "video/quicktime")
        world.model.update(library: world.library([video], authority: .authoritative))
        world.model.openOnScreen()
        #expect(world.model.play(video.uid))

        world.model.setLibraryCovered(true)
        #expect(world.model.playingUID == nil)
        #expect(!world.model.play(video.uid))
        #expect(world.model.playingUID == nil)

        world.model.setLibraryCovered(false)
        #expect(world.model.play(video.uid))
        #expect(world.model.playingUID == video.uid)
    }

    /// The app returns from the background on a later day: the new day shows at once when the area is closed, and
    /// as soon as the open area closes.
    @Test func aDayThatEndedInTheBackgroundIsReplacedOnReturn() {
        let world = World()
        world.model.update(
            library: world.library(
                [
                    world.item("today", 2025),
                    PhotoItem(
                        uid: world.uid("tomorrow"), captureTime: world.date(2025, 11, 29), mediaType: "image/jpeg"),
                ],
                authority: .authoritative))
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [world.uid("today")])
        let firstDay = world.model.dayID

        world.clock.now = world.date(2026, 11, 29, hour: 10)
        world.model.sceneDidBecomeActive()
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [world.uid("tomorrow")])
        #expect(world.model.dayID != firstDay)

        // Open across midnight without any notification: closing shows the new day.
        world.model.openOnScreen()
        world.clock.now = world.date(2026, 11, 30, hour: 10)
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [world.uid("tomorrow")])
        world.model.close()
        #expect(world.model.content.stacks.isEmpty)
    }

    @Test func theDisplayCalendarIsTheCalendarOfTheShownMemories() {
        let world = World()
        world.model.update(library: world.library([world.item("a", 2025)], authority: .authoritative))
        #expect(world.model.displayCalendar.timeZone.identifier == "Europe/Vienna")
    }

    @Test func theViewerNeverHidesTheAreaAndOnlySelectionFiltersOrSearchDo() {
        #expect(OnThisDayHostState(showsWholeLibrary: true).allowsArea)
        #expect(!OnThisDayHostState(showsWholeLibrary: false).allowsArea)
        #expect(!OnThisDayHostState(showsWholeLibrary: true, isSelecting: true).allowsArea)
        #expect(!OnThisDayHostState(showsWholeLibrary: true, hasFilterOrSearch: true).allowsArea)
        let blocked = OnThisDayHostState(
            showsWholeLibrary: true, isSelecting: true, hasFilterOrSearch: true, showsPhotoGrid: false)
        #expect(blocked.blockersToEndForRoute == (selection: true, filterOrSearch: true, overview: true))
    }

    /// Years and Months of the Mac show no photo grid: the area hides there, but the calendar control stays
    /// enabled and returns to the photo grid itself.
    @Test func anOverviewHidesTheAreaButTheControlStillOpensIt() {
        let overview = OnThisDayHostState(showsWholeLibrary: true, showsPhotoGrid: false)
        #expect(!overview.allowsArea)
        #expect(overview.canOpenFromControl)
        #expect(overview.blockersToEndForRoute == (selection: false, filterOrSearch: false, overview: true))
        #expect(!OnThisDayHostState(showsWholeLibrary: true, isSelecting: true).canOpenFromControl)
        #expect(!OnThisDayHostState(showsWholeLibrary: true, hasFilterOrSearch: true).canOpenFromControl)
        #expect(!OnThisDayHostState(showsWholeLibrary: false).canOpenFromControl)
    }

    @Test func aDayChangeWhileTheViewerIsOpenOverTheAreaWaitsForTheAreaToClose() {
        let world = World()
        world.model.update(library: world.library([world.item("a", 2025)], authority: .authoritative))
        world.model.openOnScreen()
        let shown = world.model.content.stacks.map(\.id)

        // The viewer opens over the area: the area stays open, so a new day waits.
        world.clock.now = world.date(2026, 11, 29, hour: 10)
        world.model.referenceContextChanged()

        #expect(world.model.isExpanded)
        #expect(world.model.content.stacks.map(\.id) == shown)
    }

    // MARK: Account lifecycle

    @Test func resetClearsTheFeatureStateForSignOutOrAnAccountChange() {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("video"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4")
        world.model.update(library: world.library([video], authority: .authoritative))
        world.model.openOnScreen()
        _ = world.model.play(video.uid)

        world.model.reset()

        #expect(world.model.content == .unavailable)
        #expect(!world.model.isExpanded)
        #expect(world.model.playingUID == nil)
        #expect(!world.model.hasUnseenMemories)
    }
}

// MARK: - Fixtures

@MainActor
private final class World {
    final class Clock { var now: Date = .distantPast }

    let clock = Clock()
    let model: OnThisDayModel
    let calendar: Calendar

    /// `calendar` builds the dates of the tests; `shownCalendar` is the calendar of the model's shown day.
    init(
        store: InMemorySeenStore = InMemorySeenStore(), account: String = "account",
        shownCalendar: Calendar.Identifier = .gregorian
    ) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        self.calendar = calendar
        var shown = Calendar(identifier: shownCalendar)
        shown.timeZone = calendar.timeZone
        let clock = clock
        model = OnThisDayModel(
            accountID: account,
            seenStore: store,
            now: { clock.now },
            calendar: { shown },
            observesSystemChanges: false
        )
        clock.now = date(2026, 11, 28, hour: 10)
    }

    func makeModel(account: String, seenStore: OnThisDaySeenStoring = InMemorySeenStore()) -> OnThisDayModel {
        let clock = clock
        let calendar = calendar
        return OnThisDayModel(
            accountID: account, seenStore: seenStore, now: { clock.now }, calendar: { calendar },
            observesSystemChanges: false)
    }

    static func account(_ id: String) -> OnThisDayAccount {
        OnThisDayAccount(id: id) { InMemorySeenStore() }
    }

    func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

    func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    /// An item on 28 November of `year`.
    func item(_ id: String, _ year: Int, hour: Int = 12) -> PhotoItem {
        PhotoItem(uid: uid(id), captureTime: date(year, 11, 28, hour: hour), mediaType: "image/jpeg")
    }

    func library(
        _ items: [PhotoItem], authority: SourceInventoryAuthority, isAvailable: Bool = true
    ) -> OnThisDayLibrary {
        OnThisDayLibrary(
            snapshot: TimelineSnapshot(orderedItems: items), authority: authority, isAvailable: isAvailable)
    }
}

private final class ChangeCounter: @unchecked Sendable {
    var count = 0
}

/// Holds each search for the next memory until the test releases it, and counts the searches that were cancelled by
/// then. A search that no release reaches goes on after 30 seconds and counts as unreleased, so a wrong model fails
/// its test instead of hanging the run.
private final class SearchGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var cancelled = 0
    private var unreleased = 0

    var cancelledSearches: Int { lock.withLock { cancelled } }
    var unreleasedSearches: Int { lock.withLock { unreleased } }

    /// Blocks the calling search until `release()`, at most 30 seconds.
    func hold() {
        if semaphore.wait(timeout: .now() + .seconds(30)) == .timedOut { lock.withLock { unreleased += 1 } }
        if Task.isCancelled { lock.withLock { cancelled += 1 } }
    }

    func release() { semaphore.signal() }
}

private struct EmptyRepository: PhotosRepository {
    func loadTimeline() async throws -> [TimelineSection] { [] }
}

extension OnThisDayModel {
    /// Opens the area and reports that a host shows it, as the area view does when it appears.
    fileprivate func openOnScreen() {
        open()
        presentationChanged(isPresented: true)
    }
}

private final class InMemorySeenStore: OnThisDaySeenStoring {
    var records: [String: OnThisDaySeenRecord] = [:]
    var failsToSave = false
    /// The read fails, for example on a file that iOS keeps locked before the first unlock.
    var failsToRead = false
    private(set) var saves = 0
    func record(forAccount accountID: String) -> StoreLookup<OnThisDaySeenRecord> {
        guard !failsToRead else { return .unknown }
        return records[accountID].map { .found($0) } ?? .absent
    }
    func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) -> Bool {
        guard !failsToSave else { return false }
        records[accountID] = record
        saves += 1
        return true
    }
}
