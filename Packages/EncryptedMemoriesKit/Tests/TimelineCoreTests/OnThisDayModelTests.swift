import Foundation
import MediaByteCache
import MediaFeedCore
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
        world.model.sceneDidResignActive()
        #expect(world.model.playingUID == nil)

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
                made.append(account)
                return world.makeModel(account: account)
            }

            binding.show(first, accountID: "a")
            let model = try #require(binding.model)
            model.openOnScreen()
            binding.show(first, accountID: "a")
            #expect(binding.model === model)
            #expect(model.isExpanded)
            #expect(made == ["a"])

            // The library is retired: nothing shows until a library model is shown again, also the same one.
            binding.hide()
            #expect(binding.model === model)
            #expect(model.content == .unavailable)
            #expect(!model.isExpanded)

            let early = world.item("early", 2023)
            first.installIsolatedWholeLibraryForTesting([
                TimelineSection(id: "s", date: early.captureTime, title: "", items: [early])
            ])
            binding.show(first, accountID: "a")
            for _ in 0..<50 where model.content.stacks.isEmpty { await Task.yield() }
            #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [early.uid])
            binding.hide()

            binding.show(second, accountID: "a")
            let a = world.item("a", 2025)
            second.installIsolatedWholeLibraryForTesting([
                TimelineSection(id: "s", date: a.captureTime, title: "", items: [a])
            ])
            for _ in 0..<50 where model.content.stacks.isEmpty { await Task.yield() }
            #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [a.uid])
            // The retired library no longer feeds the model.
            let b = world.item("b", 2024)
            first.installIsolatedWholeLibraryForTesting([
                TimelineSection(id: "s", date: b.captureTime, title: "", items: [b])
            ])
            for _ in 0..<20 { await Task.yield() }
            #expect(model.content.stacks.flatMap(\.items).map(\.uid) == [a.uid])

            // Another account starts a new model; the old one forgets what it showed.
            binding.show(second, accountID: "b")
            #expect(binding.model !== model)
            #expect(model.content == .unavailable)
            #expect(made == ["a", "b"])

            binding.end()
            #expect(binding.model == nil)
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

    @Test func aPhotoTheGridCannotPlaceGetsTheNoticeAndTheAreaStaysOpen() {
        let world = World()
        let a = world.item("a", 2025)
        world.model.update(library: world.library([a], authority: .authoritative))
        world.model.openOnScreen()

        #expect(world.model.reveal(a.uid, gridHoldsItem: false) == .targetUnavailable)

        #expect(world.model.isExpanded)
        #expect(world.model.showsTargetUnavailable)
    }

    @Test func theViewerNeverHidesTheAreaAndOnlySelectionFiltersOrSearchDo() {
        #expect(OnThisDayHostState(showsWholeLibrary: true).allowsArea)
        #expect(!OnThisDayHostState(showsWholeLibrary: false).allowsArea)
        #expect(!OnThisDayHostState(showsWholeLibrary: true, isSelecting: true).allowsArea)
        #expect(!OnThisDayHostState(showsWholeLibrary: true, hasFilterOrSearch: true).allowsArea)
        let blocked = OnThisDayHostState(showsWholeLibrary: true, isSelecting: true, hasFilterOrSearch: true)
        #expect(blocked.blockersToEndForRoute == (selection: true, filterOrSearch: true))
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

    init(store: InMemorySeenStore = InMemorySeenStore(), account: String = "account") {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        self.calendar = calendar
        let clock = clock
        model = OnThisDayModel(
            accountID: account,
            seenStore: store,
            now: { clock.now },
            calendar: { calendar },
            observesSystemChanges: false
        )
        clock.now = date(2026, 11, 28, hour: 10)
    }

    func makeModel(account: String) -> OnThisDayModel {
        let clock = clock
        let calendar = calendar
        return OnThisDayModel(
            accountID: account, seenStore: InMemorySeenStore(), now: { clock.now }, calendar: { calendar },
            observesSystemChanges: false)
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
    private var records: [String: OnThisDaySeenRecord] = [:]
    func record(forAccount accountID: String) -> OnThisDaySeenRecord? { records[accountID] }
    func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) { records[accountID] = record }
}
