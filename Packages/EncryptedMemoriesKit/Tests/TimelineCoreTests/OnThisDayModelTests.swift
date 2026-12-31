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

    /// A saved library is complete, also while the current listing cannot finish; a saved library without photos is
    /// no proof of an empty day, as it is no proof of an empty library for the grid.
    @Test func aSavedLibraryWithPhotosIsReadyAndASavedEmptyOneStillLoads() {
        let world = World()
        world.model.update(library: world.library([world.item("a", 2025)], authority: .cached))
        #expect(world.model.content == .ready(world.model.content.stacks))
        #expect(world.model.content.stacks.count == 1)

        world.model.update(library: world.library([world.item("other-day", 2025, day: 3)], authority: .cached))
        #expect(world.model.content == .ready([]))
        #expect(world.model.content.isConfirmedEmpty)

        world.model.update(library: world.library([], authority: .cached))
        #expect(world.model.content == .loading([]))
    }

    /// Offline on a new day: the saved library of an earlier launch gives the area its stacks and the calendar control
    /// its unseen marker; a listing that succeeds later replaces the memories. Through the library model's real load.
    @Test func offlineTheSavedLibraryShowsTodaysMemoriesUntilAListingReplacesThem() async throws {
        let world = World()
        let deletedElsewhere = world.item("a", 2025)
        let addedElsewhere = world.item("b", 2024)
        let offline = OfflineLibrary(saved: [deletedElsewhere], server: [addedElsewhere])
        world.model.follow(offline.timeline)
        await offline.timeline.load()
        for _ in 0..<50 where world.model.content.stacks.isEmpty { await Task.yield() }

        #expect(offline.timeline.wholeLibraryInventoryAuthority == .cached)
        #expect(world.model.content == .ready(world.model.content.stacks))
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [deletedElsewhere.uid])
        #expect(world.model.hasUnseenMemories)

        await offline.repository.connect()
        await offline.timeline.retry()
        for _ in 0..<50 where world.model.content.stacks.flatMap(\.items).map(\.uid) != [addedElsewhere.uid] {
            await Task.yield()
        }
        #expect(offline.timeline.wholeLibraryInventoryAuthority == .authoritative)
        #expect(world.model.content == .ready(world.model.content.stacks))
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [addedElsewhere.uid])
        await offline.close()
    }

    /// Offline on a day without memories, the saved library says so and names the next day with memories, instead of
    /// "Putting your memories together while the library loads".
    @Test func offlineADayWithoutMemoriesNamesTheNextDayFromTheSavedLibrary() async throws {
        let world = World()
        let december = PhotoItem(uid: world.uid("d"), captureTime: world.date(2025, 12, 3), mediaType: "image/jpeg")
        let offline = OfflineLibrary(saved: [december], server: [december])
        world.model.follow(offline.timeline)
        await offline.timeline.load()
        for _ in 0..<50 where !world.model.content.isConfirmedEmpty { await Task.yield() }

        #expect(world.model.content == .ready([]))
        await world.model.nextMemorySearch?.value
        #expect(world.model.nextMemory == .day(world.calendar.startOfDay(for: world.date(2026, 12, 3))))
        await offline.close()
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

    @Test func eachStackKeepsItsOwnCardAndTheCardFollowsItsIdentityThroughUpdates() throws {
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
        let share = try #require(world.model.beginCardShare(y1[2].uid, in: first.id))
        #expect(share.isValid)
        let revocations = ChangeCounter()
        withObservationTracking {
            _ = share.isValid
        } onChange: {
            revocations.count += 1
        }

        // An earlier photo of the same day arrives while the stack is open; the shown card stays the same photo.
        let earlier = world.item("y1-early", 2025, hour: 6)
        world.model.update(library: world.library([earlier] + y1 + y2, authority: .authoritative))
        #expect(world.model.currentItem(in: first.id)?.uid == y1[2].uid)
        #expect(world.model.position(in: first.id) == OnThisDayPosition(index: 3, count: 5))
        #expect(share.isValid, "The same card remains selected after a library refresh")
        #expect(revocations.count == 0)

        world.model.showNext(in: first.id)
        world.model.showNext(in: first.id)
        #expect(world.model.position(in: first.id)?.index == 4)
        world.model.showPrevious(in: first.id)
        #expect(world.model.currentItem(in: first.id)?.uid == y1[2].uid)
        #expect(!share.isValid, "Returning to the photo does not revive its old share")
        #expect(revocations.count == 1, "A presentation can observe the original card's revocation")
        #expect(world.model.beginCardShare(y1[2].uid, in: first.id)?.isValid == true)
    }

    @Test func deletingTheShownCardMovesToItsNeighbourAndAnEmptiedStackDisappears() {
        let world = World()
        let y1 = (0..<3).map { world.item("y1-\($0)", 2025, hour: 8 + $0) }
        let y2 = [world.item("y2", 2024)]
        world.model.update(library: world.library(y1 + y2, authority: .authoritative))
        world.model.openOnScreen()
        let stackID = world.model.content.stacks[0].id
        world.model.select(index: 2, in: stackID)
        #expect(world.model.canShareShownItem(y1[2].uid, in: stackID))

        world.model.update(library: world.library([y1[0], y1[1]] + y2, authority: .authoritative))
        #expect(world.model.currentItem(in: stackID)?.uid == y1[1].uid)
        #expect(!world.model.canShareShownItem(y1[2].uid, in: stackID))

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

    /// Photos from this year are no earlier photos: a library with only a photo from this morning, from yesterday or
    /// from January says at once that memories need a photo from an earlier year, and no search runs. A photo from
    /// last year, also from its last day, starts the search.
    @Test func photosFromThisYearMeanNoEarlierPhotos() async throws {
        let world = World()
        let thisYear = [
            PhotoItem(
                uid: world.uid("morning"), captureTime: world.date(2026, 11, 28, hour: 8), mediaType: "image/jpeg"),
            PhotoItem(uid: world.uid("yesterday"), captureTime: world.date(2026, 11, 27), mediaType: "image/jpeg"),
            PhotoItem(uid: world.uid("january"), captureTime: world.date(2026, 1, 1, hour: 0), mediaType: "image/jpeg"),
        ]
        for photo in thisYear {
            world.model.update(library: world.library([photo], authority: .authoritative))
            #expect(world.model.content.isConfirmedEmpty)
            #expect(world.model.nextMemory == .noEarlierPhotos)
            #expect(world.model.nextMemorySearch == nil)
        }

        let lastYear = PhotoItem(
            uid: world.uid("december-31"), captureTime: world.date(2025, 12, 31, hour: 23), mediaType: "image/jpeg")
        world.model.update(library: world.library(thisYear + [lastYear], authority: .authoritative))
        #expect(world.model.nextMemory == .searching)
        await world.model.nextMemorySearch?.value
        #expect(world.model.nextMemory == .day(world.calendar.startOfDay(for: world.date(2026, 12, 31))))
    }

    /// The empty day never swaps its text while a search runs: without an earlier photo the sentence shows with the
    /// empty day, with one the day says "No memories on this day" until the next day arrives, and a newer library of
    /// the same day keeps that answer until its own search answers. Another day starts over.
    @Test func theEmptyDayKeepsItsTextWhileTheSearchRuns() async throws {
        let world = World()
        let gate = SearchGate()
        world.model.findNextMemoryDay = { snapshot, reference, calendar, hidden in
            gate.hold()
            return OnThisDayQuery.nextMemoryDay(after: reference, in: snapshot, calendar: calendar, excluding: hidden)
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
        world.model.findNextMemoryDay = { snapshot, reference, calendar, hidden in
            if snapshot.items.count == 1 { gate.hold() }
            return OnThisDayQuery.nextMemoryDay(after: reference, in: snapshot, calendar: calendar, excluding: hidden)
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
        model?.findNextMemoryDay = { snapshot, reference, calendar, hidden in
            gate.hold()
            return OnThisDayQuery.nextMemoryDay(after: reference, in: snapshot, calendar: calendar, excluding: hidden)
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

    // MARK: Hidden memories

    /// A hidden photo leaves its stack at once and the shown card hands over to its neighbour; the photo stays in the
    /// library. Undo shows it again on the same card.
    @Test func aHiddenPhotoLeavesItsStackAndUndoPutsItBackOnItsCard() throws {
        let world = World()
        let morning = world.item("morning", 2025, hour: 9)
        let noon = world.item("noon", 2025, hour: 12)
        let older = world.item("older", 2024)
        world.model.update(library: world.library([older, morning, noon], authority: .authoritative))
        world.model.openOnScreen()
        let stack = try #require(world.model.content.stacks.first { $0.yearsAgo == 1 })
        world.model.select(index: 1, in: stack.id)
        #expect(world.model.currentItem(in: stack.id)?.uid == noon.uid)

        let hidden = try #require(world.model.hide(noon.uid, in: stack.id))

        #expect(world.model.content.stacks.first { $0.id == stack.id }?.items.map(\.uid) == [morning.uid])
        #expect(world.model.currentItem(in: stack.id)?.uid == morning.uid)
        #expect(world.model.hiddenMemories.hiddenUIDs == [noon.uid])
        #expect(world.hiddenStore.records["account"]?.hiddenUIDs == [noon.uid])

        world.model.undoHide(hidden)

        #expect(world.model.content.stacks.first { $0.id == stack.id }?.items.map(\.uid) == [morning.uid, noon.uid])
        #expect(world.model.currentItem(in: stack.id)?.uid == noon.uid)
        #expect(world.hiddenStore.records["account"]?.hiddenUIDs == [])
    }

    /// A stack whose photos are all hidden leaves the area; with every memory hidden the day has none. The unseen
    /// marker counts only photos that are not hidden, and hiding keeps what was seen.
    @Test func aStackOfHiddenPhotosLeavesAndTheMarkerCountsOnlyShownPhotos() throws {
        let world = World()
        let lastYear = world.item("last-year", 2025)
        let twoYears = world.item("two-years", 2024)
        world.model.update(library: world.library([twoYears, lastYear], authority: .authoritative))
        #expect(world.model.hasUnseenMemories)
        let stack = try #require(world.model.content.stacks.first { $0.yearsAgo == 2 })

        world.model.hide(twoYears.uid, in: stack.id)
        #expect(world.model.content.stacks.map(\.yearsAgo) == [1])
        world.model.openOnScreen()
        world.model.close()
        #expect(!world.model.hasUnseenMemories)

        let remaining = try #require(world.model.content.stacks.first)
        world.model.hide(lastYear.uid, in: remaining.id)
        #expect(world.model.content == .ready([]))
        #expect(!world.model.hasUnseenMemories)
        // Shown again, the photo that was seen before it was hidden stays seen.
        world.model.hiddenMemories.showAgain(lastYear.uid)
        #expect(world.model.content.stacks.map(\.yearsAgo) == [1])
        #expect(!world.model.hasUnseenMemories)
    }

    /// Hidden memories that cannot be read are never taken for none: the area shows no memory, no marker and no next
    /// day, and nothing is written. Once they read, the memories return.
    @Test func hiddenMemoriesThatCannotBeReadShowNothingAndWriteNothing() {
        let hiddenStore = InMemoryHiddenStore()
        hiddenStore.failsToRead = true
        let world = World(hiddenStore: hiddenStore)
        let match = world.item("match", 2025)

        world.model.update(library: world.library([match], authority: .authoritative))

        #expect(world.model.content == .loading([]))
        #expect(!world.model.hasUnseenMemories)
        #expect(world.model.nextMemory == nil)
        #expect(world.model.hiddenMemories.isUnknown)
        #expect(hiddenStore.saves == 0)

        hiddenStore.failsToRead = false
        world.model.sceneDidBecomeActive()
        #expect(world.model.content.stacks.flatMap(\.items).map(\.uid) == [match.uid])
        #expect(world.model.hasUnseenMemories)
    }

    /// A photo hidden while the record cannot be read stays hidden in this window. Once the record reads, the hide
    /// applies on top of it, also over the photo's older history there, and is saved.
    @Test func aHideWhileTheRecordCannotBeReadIsSavedOnceItReads() throws {
        let hiddenStore = InMemoryHiddenStore()
        let world = World(hiddenStore: hiddenStore)
        let first = world.item("first", 2025)
        let second = world.item("second", 2024)
        // `first` was hidden and shown again an hour before.
        let earlier = world.clock.now.addingTimeInterval(-3600)
        var stored = OnThisDayHiddenSet()
        stored.hide(first.uid, capturedAt: first.captureTime, at: earlier)
        stored.showAgain(first.uid, at: earlier.addingTimeInterval(1))
        hiddenStore.records["account"] = stored
        world.model.update(library: world.library([second, first], authority: .authoritative))
        #expect(world.model.content.stacks.map(\.yearsAgo) == [1, 2])

        hiddenStore.failsToRead = true
        world.model.sceneDidBecomeActive()
        world.model.hiddenMemories.hide(first)
        #expect(hiddenStore.saves == 0)
        #expect(world.model.hiddenMemories.isUnknown)
        #expect(world.model.content == .loading([]))

        hiddenStore.failsToRead = false
        world.model.sceneDidBecomeActive()
        #expect(hiddenStore.records["account"]?.hiddenUIDs == [first.uid])
        #expect(hiddenStore.records["account"]?.acts[first.uid]?.actedAt == world.clock.now)
        #expect(world.model.content.stacks.map(\.yearsAgo) == [2])
    }

    /// A hide that could not be written stays in this window and is written with the next chance, here the return to
    /// the foreground.
    @Test func aHideThatCouldNotBeWrittenIsWrittenLater() throws {
        let hiddenStore = InMemoryHiddenStore()
        let world = World(hiddenStore: hiddenStore)
        let match = world.item("match", 2025)
        world.model.update(library: world.library([match], authority: .authoritative))
        let stack = try #require(world.model.content.stacks.first)

        hiddenStore.failsToSave = true
        world.model.hide(match.uid, in: stack.id)
        #expect(hiddenStore.saves == 0)
        #expect(world.model.content == .ready([]))

        hiddenStore.failsToSave = false
        world.model.sceneDidBecomeActive()
        #expect(hiddenStore.records["account"]?.hiddenUIDs == [match.uid])
    }

    /// Sign-out forgets a hide that was never saved.
    @Test func aSignOutForgetsAHideThatWasNeverSaved() throws {
        let hiddenStore = InMemoryHiddenStore()
        let world = World(hiddenStore: hiddenStore)
        let match = world.item("match", 2025)
        world.model.update(library: world.library([match], authority: .authoritative))
        hiddenStore.failsToRead = true
        world.model.sceneDidBecomeActive()
        world.model.hiddenMemories.hide(match)

        world.model.reset()
        hiddenStore.failsToRead = false
        world.model.hiddenMemories.readAgain()

        #expect(hiddenStore.saves == 0)
        #expect(world.model.hiddenMemories.hiddenUIDs.isEmpty)
    }

    /// A library model that goes away while the account stays, as during a Drive scope recovery, keeps a hide that is
    /// not saved yet: it is saved once the record reads, and the photo never shows again.
    @Test func aRetiredLibraryKeepsAHideThatIsNotSavedYet() throws {
        let hiddenStore = InMemoryHiddenStore()
        let world = World()
        let binding = OnThisDayAccountBinding { world.makeModel(account: $0.id, hiddenStore: hiddenStore) }
        let account = World.account("account")
        binding.follow(timeline: nil, account: account)
        let model = try #require(binding.model)
        let match = world.item("match", 2025)
        model.update(library: world.library([match], authority: .authoritative))
        hiddenStore.failsToRead = true
        model.sceneDidBecomeActive()
        model.hiddenMemories.hide(match)

        binding.follow(timeline: nil, account: account)
        #expect(binding.model === model)
        #expect(model.hiddenMemories.hiddenUIDs == [match.uid])

        hiddenStore.failsToRead = false
        model.sceneDidBecomeActive()
        model.update(library: world.library([match], authority: .authoritative))
        #expect(hiddenStore.records["account"]?.hiddenUIDs == [match.uid])
        #expect(model.hiddenMemories.hiddenUIDs == [match.uid])
        #expect(model.content == .ready([]))
    }

    /// A stack that nobody browsed keeps its card, too: Show Again from Settings puts the photo back in its place
    /// before the card, and only Undo puts it on the card.
    @Test func showAgainFromSettingsKeepsTheCardOfAStackNobodyBrowsed() throws {
        let world = World()
        let morning = world.item("morning", 2025, hour: 9)
        let noon = world.item("noon", 2025, hour: 12)
        let evening = world.item("evening", 2025, hour: 18)
        world.model.update(library: world.library([morning, noon, evening], authority: .authoritative))
        let stack = try #require(world.model.content.stacks.first)
        #expect(world.model.currentItem(in: stack.id)?.uid == morning.uid)

        world.model.hide(morning.uid, in: stack.id)
        #expect(world.model.currentItem(in: stack.id)?.uid == noon.uid)
        world.model.hiddenMemories.showAgain(morning.uid)

        #expect(world.model.currentItem(in: stack.id)?.uid == noon.uid)
        #expect(world.model.position(in: stack.id) == OnThisDayPosition(index: 1, count: 3))
    }

    /// Settings builds the hidden memories of an account once, however often its page is drawn; another account
    /// builds new ones, and no account drops them.
    @Test func settingsBuildsTheHiddenMemoriesOncePerAccount() {
        var builds = 0
        let slot = OnThisDayHiddenMemoriesSlot { account in
            builds += 1
            return OnThisDayHiddenMemories(accountID: account.id, store: InMemoryHiddenStore())
        }
        let first = World.account("first")

        let memories = slot.memories(for: first)
        for _ in 0..<5 { #expect(slot.memories(for: first) === memories) }
        #expect(builds == 1)

        #expect(slot.memories(for: World.account("second")) !== memories)
        #expect(builds == 2)
        #expect(slot.memories(for: nil) == nil)
        _ = slot.memories(for: World.account("second"))
        #expect(builds == 3)
    }

    /// The end of an account leaves nothing in Settings: the hidden memories it kept forget their unsaved hides, and
    /// the same account later gets new ones that know nothing of them.
    @Test func anEndedAccountLeavesNothingInSettings() throws {
        let store = InMemoryHiddenStore()
        let slot = OnThisDayHiddenMemoriesSlot { OnThisDayHiddenMemories(accountID: $0.id, store: store) }
        let world = World()
        let photo = world.item("photo", 2025)
        let ended = try #require(slot.memories(for: World.account("account")))
        store.failsToSave = true
        ended.hide(photo)
        #expect(ended.hiddenUIDs == [photo.uid])

        slot.end()
        store.failsToSave = false
        ended.readAgain()

        #expect(ended.hiddenUIDs.isEmpty)
        let next = try #require(slot.memories(for: World.account("account")))
        #expect(next !== ended)
        next.readAgain()
        #expect(next.hiddenUIDs.isEmpty)
        #expect(store.saves == 0)
    }

    /// A wish that is applied again over a record that already holds it changes nothing, also inside a save that tells
    /// every window at once: a hide that another window makes later survives.
    @Test func aWishAppliedAgainChangesNothingAndAnotherWindowsHideSurvives() throws {
        // An account of its own: the store posts its change notice, and tests that run at the same time post, too.
        let account = UUID().uuidString
        let store = InMemoryHiddenStore()
        store.postsNotice = true
        let world = World()
        let photo = world.item("photo", 2025)
        let other = world.item("other", 2024)
        let first = OnThisDayHiddenMemories(accountID: account, store: store)
        let second = OnThisDayHiddenMemories(accountID: account, store: store)

        // The first window hides the photo and undoes it while nothing can be written; the retry writes the wish.
        store.failsToSave = true
        first.hide(photo)
        first.showAgain(photo.uid)
        store.failsToSave = false
        first.readAgain()
        #expect(store.records[account]?.isHidden(photo.uid) == false)

        second.hide(photo)
        first.hide(other)

        #expect(store.records[account]?.hiddenUIDs == [photo.uid, other.uid])
        #expect(first.hiddenUIDs == [photo.uid, other.uid])
    }

    /// Two windows changed the same photo while nothing could be written; the second window writes first. The later
    /// change wins, every window shows what the store holds, and nothing is left to write.
    @Test func twoWindowsAgreeOnTheLaterChangeWhenTheSecondWritesFirst() {
        let windows = TwoWindows()
        windows.store.failsToSave = true
        windows.first.hide(windows.photo)
        windows.clock.now += 1
        windows.first.showAgain(windows.photo.uid)
        windows.clock.now += 1
        windows.second.hide(windows.photo)
        windows.store.failsToSave = false

        windows.second.readAgain()
        windows.first.readAgain()

        windows.expectAgreement(hidden: [windows.photo.uid])
    }

    /// The same two changes, but the first window writes first and then hides another photo.
    @Test func twoWindowsAgreeOnTheLaterChangeWhenTheFirstWritesFirst() {
        let windows = TwoWindows()
        windows.store.failsToSave = true
        windows.first.hide(windows.photo)
        windows.clock.now += 1
        windows.first.showAgain(windows.photo.uid)
        windows.clock.now += 1
        windows.second.hide(windows.photo)
        windows.store.failsToSave = false

        windows.first.readAgain()
        windows.clock.now += 1
        windows.first.hide(windows.other)

        windows.expectAgreement(hidden: [windows.photo.uid, windows.other.uid])
    }

    /// A change stays until the store holds it: when a write that does not join replaces the record during the save,
    /// the window writes its change again.
    @Test func aChangeStaysUntilTheStoreHoldsIt() {
        let windows = TwoWindows()
        windows.store.duringNextSaves = [{ records in records = records.mapValues { _ in OnThisDayHiddenSet() } }]

        windows.first.hide(windows.photo)

        windows.expectAgreement(hidden: [windows.photo.uid])
    }

    /// One refresh saves up to three times while writes during its saves keep the store from holding the act.
    @Test func aRefreshSavesUpToThreeTimes() {
        let windows = TwoWindows()
        let replace: (inout [String: OnThisDayHiddenSet]) -> Void = { records in
            records = records.mapValues { _ in OnThisDayHiddenSet() }
        }
        windows.store.duringNextSaves = [replace, replace]

        windows.first.hide(windows.photo)

        #expect(windows.store.saves == 3)
        windows.expectAgreement(hidden: [windows.photo.uid])
    }

    /// A store that cannot be read right after a save proves nothing about the act: it stays pending and is written
    /// once the store reads again.
    @Test func aChangeStaysWhenTheStoreCannotBeReadAfterItsSave() {
        let windows = TwoWindows()
        let store = windows.store
        windows.store.duringNextSaves = [
            { records in
                records = records.mapValues { _ in OnThisDayHiddenSet() }
                store.failsToRead = true
            }
        ]

        windows.first.hide(windows.photo)
        store.failsToRead = false
        windows.first.readAgain()

        windows.expectAgreement(hidden: [windows.photo.uid])
    }

    /// Reading the record writes nothing while the window has no act of its own.
    @Test func readingTheRecordWritesNothing() {
        let windows = TwoWindows()
        windows.first.readAgain()
        windows.second.readAgain()
        #expect(windows.store.saves == 0)
    }

    /// An act keeps the time when it was made, also when it is saved later.
    @Test func anActKeepsTheTimeItWasMade() {
        let windows = TwoWindows()
        windows.store.failsToSave = true
        let madeAt = windows.clock.now
        windows.first.hide(windows.photo)
        windows.clock.now += 60
        windows.store.failsToSave = false

        windows.first.readAgain()

        #expect(windows.store.records.values.first?.acts[windows.photo.uid]?.actedAt == madeAt)
    }

    /// A window shows the whole record that its save left in the store, also what another window wrote during it.
    @Test func aWindowShowsWhatAnotherWindowWroteDuringItsSave() {
        let windows = TwoWindows()
        windows.store.failsToSave = true
        windows.second.hide(windows.other)
        windows.store.failsToSave = false
        windows.clock.now += 1

        windows.first.hide(windows.photo)

        #expect(windows.first.hiddenUIDs == [windows.photo.uid, windows.other.uid])
        windows.expectAgreement(hidden: [windows.photo.uid, windows.other.uid])
    }

    /// Show All Again shows every hidden memory again and brings the photos back into their stacks.
    @Test func showAllAgainShowsEveryHiddenMemoryAgain() throws {
        let world = World()
        let lastYear = world.item("last-year", 2025)
        let twoYears = world.item("two-years", 2024)
        world.model.update(library: world.library([twoYears, lastYear], authority: .authoritative))
        world.model.hiddenMemories.hide(lastYear)
        world.model.hiddenMemories.hide(twoYears)
        #expect(world.model.content == .ready([]))

        world.model.hiddenMemories.showAllAgain()

        #expect(world.model.hiddenMemories.hiddenUIDs.isEmpty)
        #expect(world.hiddenStore.records["account"]?.hiddenUIDs == [])
        #expect(world.model.content.stacks.map(\.yearsAgo) == [1, 2])
    }

    /// Settings follows the host's account: a change to another account, a sign-out or a sign-in ends what it kept;
    /// the same account keeps it.
    @Test func settingsEndsWhatItKeptWhenTheAccountChanges() throws {
        let slot = OnThisDayHiddenMemoriesSlot {
            OnThisDayHiddenMemories(accountID: $0.id, store: InMemoryHiddenStore())
        }
        let account = World.account("account")
        let kept = try #require(slot.memories(for: account))

        #expect(!slot.accountChanged(from: "account", to: "account"))
        #expect(slot.memories(for: account) === kept)
        #expect(!slot.accountChanged(from: nil, to: nil))
        #expect(slot.memories(for: account) === kept)

        #expect(slot.accountChanged(from: "account", to: nil))
        let afterSignOut = try #require(slot.memories(for: account))
        #expect(afterSignOut !== kept)
        #expect(slot.accountChanged(from: "account", to: "other"))
        #expect(slot.memories(for: account) !== afterSignOut)
    }

    /// The next memory and the sentence about earlier photos leave hidden photos out, too.
    @Test func theNextMemoryLeavesHiddenPhotosOut() async throws {
        let world = World()
        let soon = PhotoItem(uid: world.uid("soon"), captureTime: world.date(2025, 12, 3), mediaType: "image/jpeg")
        let later = PhotoItem(uid: world.uid("later"), captureTime: world.date(2025, 12, 20), mediaType: "image/jpeg")
        world.model.update(library: world.library([soon, later], authority: .authoritative))
        world.model.hiddenMemories.hide(soon)
        await world.model.nextMemorySearch?.value
        #expect(world.model.nextMemory == .day(world.calendar.startOfDay(for: world.date(2026, 12, 20))))

        world.model.hiddenMemories.hide(later)
        #expect(world.model.nextMemory == .noEarlierPhotos)
    }

    /// A hide in one window of an account reaches its other windows through the sealed record.
    @Test func aHideInOneWindowReachesTheOtherWindowsOfTheAccount() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        // An own account identifier: tests that run at the same time post for their own accounts.
        let uid = UUID().uuidString
        _ = LibraryDatabaseLocation.prepareAccountDirectory(uid: uid, in: base)
        let account = OnThisDayAccount.sealed(uid: uid, keyPassword: "key", libraryBaseDirectory: base)
        let world = World()
        let one = world.makeModel(
            account: uid, seenStore: account.makeSeenStore(), hiddenStore: account.makeHiddenStore())
        let other = world.makeModel(
            account: uid, seenStore: account.makeSeenStore(), hiddenStore: account.makeHiddenStore())
        let match = world.item("match", 2025)
        one.update(library: world.library([match], authority: .authoritative))
        other.update(library: world.library([match], authority: .authoritative))
        let stack = try #require(one.content.stacks.first)

        one.hide(match.uid, in: stack.id)

        #expect(other.content == .ready([]))
        #expect(other.hiddenMemories.hiddenUIDs == [match.uid])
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
            world.model.openOnScreen()
            let stack = try #require(world.model.content.stacks.first)
            #expect(world.model.canShareShownItem(a.uid, in: stack.id))

            timeline.installIsolatedWholeLibraryForTesting([])
            #expect(world.model.currentItem(in: stack.id)?.uid == a.uid, "The card still shows its earlier snapshot")
            #expect(!world.model.canShareShownItem(a.uid, in: stack.id), "The current library no longer has the photo")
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

        /// A Drive scope recovery keeps the hidden memories: the library model goes away, the recovery deletes the
        /// account's local data, and with the rebuilt library the hidden photo stays out of the area, the query, a new
        /// window such as the one that the widget export follows, and Settings. The sign-out purge removes them.
        @Test func aScopeRecoveryKeepsTheHiddenMemoriesAndTheSignOutPurgeRemovesThem() async throws {
            let world = World()
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: base) }
            let feed = ThumbnailFeedCore(
                cache: ThumbnailCache(rootDirectory: base.appendingPathComponent("thumbnails")), loader: NoThumbnails())
            // An own account identifier: tests that run at the same time post for their own accounts.
            let uid = UUID().uuidString
            LibraryDatabaseLocation.prepareAccountDirectory(uid: uid, in: base)
            let account = OnThisDayAccount.sealed(uid: uid, keyPassword: "key", libraryBaseDirectory: base)
            let make: (OnThisDayAccount) -> OnThisDayModel = {
                world.makeModel(account: $0.id, seenStore: $0.makeSeenStore(), hiddenStore: $0.makeHiddenStore())
            }
            let binding = OnThisDayAccountBinding(makeModel: make)
            let hidden = world.item("hidden", 2025)
            let kept = world.item("kept", 2024)
            let sections = [TimelineSection(id: "s", date: hidden.captureTime, title: "", items: [hidden, kept])]
            let lost = TimelineViewModel(repository: EmptyRepository(), feed: feed)
            lost.installIsolatedWholeLibraryForTesting(sections)
            binding.follow(timeline: lost, account: account)
            let model = try #require(binding.model)
            for _ in 0..<50 where model.content.stacks.count < 2 { await Task.yield() }
            let stack = try #require(model.content.stacks.first { $0.yearsAgo == 1 })
            model.hide(hidden.uid, in: stack.id)
            let settings = account.makeHiddenMemories()
            #expect(settings.hiddenUIDs == [hidden.uid])

            // The recovery: the library model goes away, the local data of the lost scope is deleted, and a new library
            // model of the same account follows.
            binding.follow(timeline: nil, account: account)
            #expect(
                LibraryDatabaseLocation.purgeAccountData(
                    uid: uid, in: base, keeping: LibraryDatabaseLocation.scopeRecoveryKeptFileNames))
            let rebuilt = TimelineViewModel(repository: EmptyRepository(), feed: feed)
            rebuilt.installIsolatedWholeLibraryForTesting(sections)
            binding.follow(timeline: rebuilt, account: account)
            for _ in 0..<50 where model.content.stacks.isEmpty { await Task.yield() }
            // The return to the foreground reads the stored record again.
            model.sceneDidBecomeActive()

            #expect(binding.model === model)
            #expect(model.hiddenMemories.hiddenUIDs == [hidden.uid])
            #expect(model.content == .ready(model.content.stacks))
            #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [kept.uid])
            let query = OnThisDayQuery.stacks(
                in: rebuilt.wholeLibraryTimeline, referenceDate: world.clock.now, calendar: world.calendar,
                excluding: model.hiddenMemories.hiddenUIDs)
            #expect(query.flatMap(\.items).map(\.uid) == [kept.uid])
            let window = OnThisDayAccountBinding(makeModel: make)
            window.follow(timeline: rebuilt, account: account)
            let other = try #require(window.model)
            for _ in 0..<50 where other.content.stacks.isEmpty { await Task.yield() }
            #expect(other.hiddenMemories.hiddenUIDs == [hidden.uid])
            #expect(other.content.stacks.flatMap(\.items).map(\.uid) == [kept.uid])
            settings.readAgain()
            #expect(settings.hiddenUIDs == [hidden.uid])

            // Sign-out: the purge of every local root removes the hidden memories with the account.
            binding.follow(timeline: nil, account: nil)
            window.follow(timeline: nil, account: nil)
            let suiteName = "scope-recovery-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
            let claim = try #require(
                BackupLocalDataPurge.claimSignOutPurge(
                    defaults: defaults, roots: [base.appendingPathComponent("EncryptedMemories", isDirectory: true)]))
            #expect(claim.perform(defaults: defaults).succeeded)
            #expect(account.makeHiddenMemories().hiddenUIDs.isEmpty)
            await feed.stopPrefetch()
        }
    #endif

    // MARK: Viewer, presentation and notices

    @Test func openingTheViewerStopsPlaybackAndContinuesToEarlierYears() throws {
        let world = World()
        let video = PhotoItem(
            uid: world.uid("video"), captureTime: world.date(2025, 11, 28, hour: 8), mediaType: "video/mp4",
            durationSeconds: 5)
        let photo = world.item("photo", 2025, hour: 9)
        let earlier = world.item("earlier", 2023)
        world.model.update(library: world.library([video, photo, earlier], authority: .authoritative))
        world.model.openOnScreen()
        let stackID = world.model.content.stacks[0].id
        #expect(world.model.play(video.uid))

        let request = try #require(world.model.viewerRequest(for: video.uid, in: stackID))

        #expect(world.model.playingUID == nil)
        #expect(request.item.uid == video.uid)
        #expect(request.items.map(\.uid) == [video.uid, photo.uid, earlier.uid])
        #expect(world.model.isExpanded)
        #expect(world.model.viewerRequest(for: world.uid("unknown"), in: stackID) == nil)
    }

    @Test func aHideInAnotherWindowRemovesAnEarlierYearFromOpenViewerPages() throws {
        let account = UUID().uuidString
        let hiddenStore = InMemoryHiddenStore()
        hiddenStore.postsNotice = true
        let viewer = World(account: account, hiddenStore: hiddenStore)
        let otherWindow = World(account: account, hiddenStore: hiddenStore)
        let lastYear = viewer.item("last-year", 2025)
        let earlier = viewer.item("earlier", 2023)
        viewer.model.update(library: viewer.library([lastYear, earlier], authority: .authoritative))
        viewer.model.openOnScreen()
        let stackID = try #require(viewer.model.content.stacks.first?.id)
        let opened = try #require(viewer.model.viewerRequest(for: lastYear.uid, in: stackID))
        #expect(opened.items.map(\.uid) == [lastYear.uid, earlier.uid])

        otherWindow.model.hiddenMemories.hide(earlier)

        guard case .replace(let remaining, let current) = viewer.model.viewerPageChange(in: opened.items, current: 1)
        else {
            Issue.record("the viewer should move off the hidden page")
            return
        }
        #expect(remaining.items.map(\.uid) == [lastYear.uid])
        #expect(current == 0)
    }

    @Test func hidingTheLastMemoryClosesWithoutReplacingThePages() throws {
        let world = World()
        let photo = world.item("last-memory", 2025)
        world.model.update(library: world.library([photo], authority: .authoritative))
        let stackID = try #require(world.model.content.stacks.first?.id)
        let opened = try #require(world.model.viewerRequest(for: photo.uid, in: stackID))

        world.model.hiddenMemories.hide(photo)

        guard case .close = world.model.viewerPageChange(in: opened.items, current: 0) else {
            Issue.record("the viewer should close when no page remains")
            return
        }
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
            accountID: "account", seenStore: InMemorySeenStore(), hiddenStore: InMemoryHiddenStore(), now: { now },
            calendar: { zone.calendar }, observesSystemChanges: false)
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
            accountID: "account", seenStore: InMemorySeenStore(), hiddenStore: InMemoryHiddenStore(), now: { now },
            calendar: { zone.calendar }, observesSystemChanges: false)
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

    @Test(arguments: [true, false])
    func onlyAPhotoThatLeftTheLibraryShowsTheNotice(gridHoldsItem: Bool) {
        let world = World()
        let a = world.item("a", 2025)
        let b = world.item("b", 2025, hour: 13)
        world.model.update(library: world.library([a, b], authority: .authoritative))
        world.model.openOnScreen()
        world.model.update(library: world.library([b], authority: .authoritative))

        #expect(world.model.reveal(a.uid, gridHoldsItem: gridHoldsItem) == .targetUnavailable)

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
    let hiddenStore: InMemoryHiddenStore

    /// `calendar` builds the dates of the tests; `shownCalendar` is the calendar of the model's shown day.
    init(
        store: InMemorySeenStore = InMemorySeenStore(), account: String = "account",
        shownCalendar: Calendar.Identifier = .gregorian, hiddenStore: InMemoryHiddenStore = InMemoryHiddenStore()
    ) {
        self.hiddenStore = hiddenStore
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        self.calendar = calendar
        var shown = Calendar(identifier: shownCalendar)
        shown.timeZone = calendar.timeZone
        let clock = clock
        model = OnThisDayModel(
            accountID: account,
            seenStore: store,
            hiddenStore: hiddenStore,
            now: { clock.now },
            calendar: { shown },
            observesSystemChanges: false
        )
        clock.now = date(2026, 11, 28, hour: 10)
    }

    func makeModel(
        account: String, seenStore: OnThisDaySeenStoring = InMemorySeenStore(),
        hiddenStore: any SealedRecordStoring<OnThisDayHiddenSet> = InMemoryHiddenStore()
    ) -> OnThisDayModel {
        let clock = clock
        let calendar = calendar
        return OnThisDayModel(
            accountID: account, seenStore: seenStore, hiddenStore: hiddenStore, now: { clock.now },
            calendar: { calendar }, observesSystemChanges: false)
    }

    static func account(_ id: String) -> OnThisDayAccount {
        OnThisDayAccount(id: id, makeSeenStore: { InMemorySeenStore() }, makeHiddenStore: { InMemoryHiddenStore() })
    }

    func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

    func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    /// An item on `day` November of `year`.
    func item(_ id: String, _ year: Int, day: Int = 28, hour: Int = 12) -> PhotoItem {
        PhotoItem(uid: uid(id), captureTime: date(year, 11, day, hour: hour), mediaType: "image/jpeg")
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

/// Two windows of one account with the hidden memories of a store that posts its change notice inside the save, as
/// the sealed store does, and a clock that the test moves.
@MainActor
private struct TwoWindows {
    let clock: World.Clock
    let store: InMemoryHiddenStore
    let first: OnThisDayHiddenMemories
    let second: OnThisDayHiddenMemories
    let photo: PhotoItem
    let other: PhotoItem
    private let account: String

    init() {
        // An account of its own: tests that run at the same time post, too.
        let account = UUID().uuidString
        let clock = World.Clock()
        clock.now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let store = InMemoryHiddenStore()
        store.postsNotice = true
        self.account = account
        self.clock = clock
        self.store = store
        first = OnThisDayHiddenMemories(accountID: account, store: store, now: { clock.now })
        second = OnThisDayHiddenMemories(accountID: account, store: store, now: { clock.now })
        let world = World()
        photo = world.item("photo", 2025)
        other = world.item("other", 2024)
    }

    /// The store holds `hidden`, both windows show it, and neither window has anything left to write.
    func expectAgreement(hidden: Set<PhotoUID>) {
        #expect(store.records[account]?.hiddenUIDs == hidden)
        #expect(first.hiddenUIDs == hidden)
        #expect(second.hiddenUIDs == hidden)
        let saves = store.saves
        first.readAgain()
        second.readAgain()
        #expect(store.saves == saves, "a window still had something to write")
        #expect(store.records[account]?.hiddenUIDs == hidden)
    }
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

/// The library model of a device without a connection: it holds the saved library of an earlier launch, and every
/// listing fails until `connect`.
@MainActor
private struct OfflineLibrary {
    let repository: SavedLibraryRepository
    let timeline: TimelineViewModel
    private let feed: ThumbnailFeedCore
    private let directory: URL

    init(saved: [PhotoItem], server: [PhotoItem]) {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
        repository = SavedLibraryRepository(saved: saved, server: server)
        timeline = TimelineViewModel(repository: repository, feed: feed)
    }

    func close() async {
        await feed.stopPrefetch()
        try? FileManager.default.removeItem(at: directory)
    }
}

private actor SavedLibraryRepository: PhotosRepository {
    private let saved: [PhotoItem]
    private let server: [PhotoItem]
    private var online = false

    init(saved: [PhotoItem], server: [PhotoItem]) {
        self.saved = saved
        self.server = server
    }

    func connect() { online = true }

    func cachedTimeline() async -> [TimelineSection]? { Self.sections(saved) }

    func loadTimeline() async throws -> [TimelineSection] {
        guard online else { throw URLError(.notConnectedToInternet) }
        return Self.sections(server)
    }

    private static func sections(_ items: [PhotoItem]) -> [TimelineSection] {
        let newestFirst = items.sorted { $0.captureTime > $1.captureTime }
        return newestFirst.first.map { [TimelineSection(id: "s", date: $0.captureTime, title: "", items: newestFirst)] }
            ?? []
    }
}

extension OnThisDayModel {
    /// Opens the area and reports that a host shows it, as the area view does when it appears.
    fileprivate func openOnScreen() {
        open()
        presentationChanged(isPresented: true)
    }
}

private typealias InMemorySeenStore = InMemoryStore<OnThisDaySeenRecord>
private typealias InMemoryHiddenStore = InMemoryStore<OnThisDayHiddenSet>

private final class InMemoryStore<Record: SealedRecord>: SealedRecordStoring {
    var records: [String: Record] = [:]
    var failsToSave = false
    /// The read fails, for example on a file that iOS keeps locked before the first unlock.
    var failsToRead = false
    /// Posts the record's change notice inside `save`, as the sealed store does. A test that sets it uses an account of
    /// its own, because tests that run at the same time also post.
    var postsNotice = false
    /// Each runs once inside one of the next saves, in order, after the write and before the notice: for example a
    /// writer that does not join, which the sealed store cannot be.
    var duringNextSaves: [(inout [String: Record]) -> Void] = []
    private(set) var saves = 0
    func record(forAccount accountID: String) -> StoreLookup<Record> {
        guard !failsToRead else { return .unknown }
        return records[accountID].map { .found($0) } ?? .absent
    }
    func save(_ record: Record, forAccount accountID: String) -> Bool {
        guard !failsToSave else { return false }
        records[accountID] = record
        saves += 1
        if !duringNextSaves.isEmpty { duringNextSaves.removeFirst()(&records) }
        if postsNotice { NotificationCenter.default.post(name: Record.changedNotification, object: accountID) }
        return true
    }
}
