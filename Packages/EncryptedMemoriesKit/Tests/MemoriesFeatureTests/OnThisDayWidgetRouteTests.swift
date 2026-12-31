import AppleSecurityCore
import CryptoKit
import Foundation
import KeychainTestSupport
import OnThisDayWidgetCore
import PhotosCore
import Testing

@testable import MemoriesFeature
@testable import TimelineCore

/// A widget link to a photo: the photo of the token goes through "Show in Library", also when its day has passed. A
/// complete library without that photo shows the notice; a link that cannot be resolved keeps the On This Day area open.
@MainActor
@Suite struct OnThisDayWidgetRouteTests {
    private let keychain = MemoryKeychainStore()
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        return calendar
    }()

    private let clock = LinkClock()
    private let waits = AsyncStream<Void>.makeStream()

    /// The links' monotonic clock: the start of the test plus what a test advances it by.
    private final class LinkClock {
        let start = ContinuousClock.now
        var advanced: Duration = .zero
        var expired = false
        var now: ContinuousClock.Instant { start.advanced(by: advanced) }
    }

    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 10))! }

    private func item(_ id: String, _ year: Int, day: Int = 28) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: id),
            captureTime: calendar.date(from: DateComponents(year: year, month: 11, day: day, hour: 12))!,
            mediaType: "image/jpeg")
    }

    private func model(_ items: [PhotoItem], authority: SourceInventoryAuthority = .authoritative) -> OnThisDayModel {
        let now = now
        let clock = clock
        let calendar = calendar
        let model = OnThisDayModel(
            accountID: "account",
            seenStore: OnThisDaySealedSeenStore(accountDirectory: root, accountID: "account", keyPassword: "pw"),
            hiddenStore: OnThisDaySealedHiddenStore(accountDirectory: root, accountID: "account", keyPassword: "pw"),
            now: { now }, calendar: { calendar }, observesSystemChanges: false, linkClock: { clock.now })
        model.waitUntilLinkDeadline = { [waits] _ in
            if clock.expired { return }
            waits.continuation.yield()
            let timer = AsyncStream<Void>.makeStream()
            for await _ in timer.stream { break }
        }
        model.update(library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: items), authority: authority))
        return model
    }

    private func waitForReader() async {
        for await _ in waits.stream { break }
    }

    private func folder(withKey: Bool = true, url: URL? = nil) throws -> (OnThisDayWidgetFolder, SymmetricKey) {
        let key = SymmetricKey(size: .bits256)
        if withKey {
            _ = try keychain.dataOrInsert(key.withUnsafeBytes { Data($0) }, for: OnThisDayWidgetFolder.keyItem)
        }
        return (OnThisDayWidgetFolder(url: url ?? root, keychain: keychain), key)
    }

    /// The widget's link to the photo `uid`.
    private func link(to uid: PhotoUID, key: SymmetricKey) -> AppRoute {
        .onThisDayPhoto(token: OnThisDayWidgetLink.token(for: uid, keys: .init(widgetKey: key)))
    }

    /// Opens a widget link to `uid` in `model`, as the host does, and lets the library area take it.
    private func open(
        _ uid: PhotoUID, in model: OnThisDayModel, key: SymmetricKey, folder: OnThisDayWidgetFolder,
        timeout: Duration = .zero
    ) async -> PhotoUID? {
        model.open(for: link(to: uid, key: key))
        return await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: timeout)
    }

    /// A wait that ran to its end is done with the link, so a later appearance of the area does not show the photo
    /// again.
    @Test func aKnownTokenShowsItsPhotoInTheLibrary() async throws {
        let photo = item("a", 2025)
        let model = model([photo, item("b", 2022)])
        let (folder, key) = try folder()
        let signal = model.linkRequestSignal
        #expect(await open(photo.uid, in: model, key: key, folder: folder) == photo.uid)
        #expect(model.linkRequestSignal == signal + 1)
        #expect(await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .zero) == nil)
    }

    /// The photo was deleted, also on another device, before the tap: the area shows "No longer in your library".
    @Test func aTokenOfAPhotoThatLeftTheLibraryShowsTheNotice() async throws {
        let model = model([item("a", 2025)])
        let (folder, key) = try folder()
        let notices = model.targetUnavailableNotice
        #expect(await open(PhotoUID(volumeID: "v", nodeID: "elsewhere"), in: model, key: key, folder: folder) == nil)
        #expect(model.pendingLink() == nil)
        #expect(model.showsTargetUnavailable)
        #expect(model.targetUnavailableNotice == notices + 1)
    }

    /// After midnight the widget still shows the photos of the day before until the app writes the new day; the app
    /// has moved on to the new day. A tap on such a photo opens that photo, not the area of the new day.
    @Test func aTokenOfAPassedDayShowsItsPhotoInTheLibrary() async throws {
        let yesterday = item("y", 2025, day: 27)
        let model = model([yesterday, item("a", 2025)])
        let (folder, key) = try folder()
        #expect(await open(yesterday.uid, in: model, key: key, folder: folder) == yesterday.uid)
        #expect(!model.showsTargetUnavailable)
    }

    /// A photo of a passed day that left the library before the tap shows the notice.
    @Test func aTokenOfAPassedDayWhosePhotoLeftShowsTheNotice() async throws {
        let yesterday = item("y", 2025, day: 27)
        let model = model([item("a", 2025)])
        let (folder, key) = try folder()
        #expect(await open(yesterday.uid, in: model, key: key, folder: folder) == nil)
        #expect(model.showsTargetUnavailable)
    }

    /// A memory hidden after the widget took it is gone for On This Day: the tap shows the notice, never the photo.
    @Test func aTokenOfAHiddenMemoryShowsTheNotice() async throws {
        let photo = item("a", 2025)
        let model = model([photo, item("b", 2022)])
        let (folder, key) = try folder()
        let stack = try #require(model.content.stacks.first { $0.items.contains { $0.uid == photo.uid } })
        let beforeHide = try #require(model.linkablePhotos)
        #expect(beforeHide.uids.contains(photo.uid))
        try #require(model.hide(photo.uid, in: stack.id) != nil)
        model.open(for: link(to: photo.uid, key: key))
        let request = try #require(model.takeLink())
        let snapshot = TimelineSnapshot(orderedItems: [photo])
        model.update(library: OnThisDayLibrary(snapshot: snapshot, authority: .hydrating))
        #expect(OnThisDayWidgetRoute.finishLookup(of: photo.uid, for: request, in: model) == nil)
        #expect(model.pendingLink() == request)
        #expect(!model.showsTargetUnavailable)

        model.update(library: OnThisDayLibrary(snapshot: snapshot, authority: .authoritative))
        #expect(OnThisDayWidgetRoute.finishLookup(of: photo.uid, for: request, in: model) == nil)
        #expect(model.pendingLink() == nil)
        #expect(model.showsTargetUnavailable)
    }

    /// The widget of another account, or of the time before a sign-out, made the token under another key: no photo of
    /// this library has it, so the tap shows the notice.
    @Test func aTokenUnderAnotherKeyShowsTheNotice() async throws {
        let photo = item("a", 2025)
        let model = model([photo])
        let (folder, _) = try folder()
        #expect(await open(photo.uid, in: model, key: SymmetricKey(size: .bits256), folder: folder) == nil)
        #expect(model.showsTargetUnavailable)
    }

    /// The token names one photo, also one that is no longer the shown card of its year, for example after the
    /// person moved the stack before the widget took the new card.
    @Test func aTokenOfAPhotoThatIsNoShownCardShowsThatPhoto() async throws {
        let shown = item("a", 2025)
        var second = item("b", 2025)
        second = PhotoItem(
            uid: second.uid, captureTime: shown.captureTime.addingTimeInterval(3_600), mediaType: "image/jpeg")
        let model = model([shown, second])
        let (folder, key) = try folder()
        let firstCard = try #require(OnThisDayWidgetExporter.cards(of: model.content.stacks).first?.uid)
        let other = firstCard == shown.uid ? second : shown
        #expect(await open(other.uid, in: model, key: key, folder: folder) == other.uid)
    }

    /// Switch off or sign-out removed the key: no token can be checked, so the area opens without a notice.
    @Test func withoutTheKeyEveryTokenKeepsTheArea() async throws {
        let photo = item("a", 2025)
        let model = model([photo])
        let (folder, key) = try folder(withKey: false)
        #expect(await open(photo.uid, in: model, key: key, folder: folder) == nil)
        #expect(!model.showsTargetUnavailable)
    }

    /// A link reads only the key: it finds its photo without ever looking up the folder in the group container.
    @Test func aLinkNeverLooksUpTheGroupContainer() async throws {
        let photo = item("a", 2025)
        let model = model([photo])
        let (_, key) = try folder()
        let lookups = Recorder<URL?>()
        let folder = OnThisDayWidgetFolder(
            resolvingURL: {
                lookups.append(nil)
                return nil
            }, keychain: keychain)
        #expect(await open(photo.uid, in: model, key: key, folder: folder) == photo.uid)
        #expect(lookups.count == 0)
    }

    /// A library that is still loading after a start: the link waits for the day, then keeps the area when the time
    /// runs out.
    @Test func aDayThatIsNotReadyInTimeKeepsTheArea() async throws {
        let photo = item("a", 2025)
        let model = model([photo], authority: .hydrating)
        let (folder, key) = try folder()
        clock.expired = true
        #expect(await open(photo.uid, in: model, key: key, folder: folder, timeout: .seconds(10)) == nil)
        #expect(model.pendingLink() == nil)
        #expect(!model.showsTargetUnavailable)
    }

    /// While the library still loads, a photo of a passed day may not be known yet: the link neither opens a photo nor
    /// says that it is gone.
    @Test func aLoadingLibraryNeverCallsAPhotoGone() async throws {
        let model = model([item("a", 2025)], authority: .hydrating)
        let (folder, key) = try folder()
        let missing = PhotoUID(volumeID: "v", nodeID: "elsewhere")
        #expect(await open(missing, in: model, key: key, folder: folder, timeout: .zero) == nil)
        #expect(!model.showsTargetUnavailable)
    }

    /// The day becomes ready only after the link has read the widget key, so the link has to wait for it.
    @Test func aDayThatBecomesReadyWhileTheLinkWaitsShowsThePhoto() async throws {
        let photo = item("a", 2025)
        let model = model([photo], authority: .hydrating)
        let (folder, key) = try folder()
        let reads = keychain.reads.count
        let waiting = Task { await open(photo.uid, in: model, key: key, folder: folder, timeout: .seconds(5)) }
        await waitForReader()
        #expect(keychain.reads.count > reads, "the link read the widget key")
        model.update(
            library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [photo]), authority: .authoritative))
        #expect(await waiting.value == photo.uid)
    }

    /// A link that the library area did not take in time does nothing: a later return to the area never jumps.
    @Test func anExpiredLinkDoesNothing() async throws {
        let photo = item("a", 2025)
        let model = model([photo])
        let (folder, key) = try folder()
        model.open(for: link(to: photo.uid, key: key))
        clock.advanced = OnThisDayModel.linkRequestLifetime + .seconds(1)
        #expect(await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .zero) == nil)
        #expect(model.pendingLink() == nil)
    }

    /// The deadline counts until the library area takes the link: a link taken after 25 seconds whose wait for the day
    /// ends 8 seconds later still shows its photo.
    @Test func aLinkTakenInTimeStillActsAfterALongWait() async throws {
        let photo = item("a", 2025)
        let model = model([photo], authority: .hydrating)
        let (folder, key) = try folder()
        model.open(for: link(to: photo.uid, key: key))
        clock.advanced = .seconds(25)
        let waiting = Task {
            await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .seconds(5))
        }
        await waitForReader()
        clock.advanced = .seconds(33)
        model.update(
            library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [photo]), authority: .authoritative))
        #expect(await waiting.value == photo.uid)
    }

    /// SwiftUI starts the area's task again, for example when the library window shows: the first wait is cancelled
    /// after the second one took the link, and the second one shows the photo.
    @Test func aWaitThatStartsAgainShowsThePhoto() async throws {
        let photo = item("a", 2025)
        let model = model([photo], authority: .hydrating)
        let (folder, key) = try folder()
        let first = Task { await open(photo.uid, in: model, key: key, folder: folder, timeout: .seconds(5)) }
        await waitForReader()
        let second = Task {
            await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .seconds(5))
        }
        await waitForReader()
        first.cancel()
        #expect(await first.value == nil)
        model.update(
            library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [photo]), authority: .authoritative))
        #expect(await second.value == photo.uid)
        #expect(model.pendingLink() == nil)
    }

    /// The same start again after the link's lifetime ran out while the first wait held it: the link still shows its
    /// photo, because a wait that holds it keeps it.
    @Test func aWaitThatStartsAgainLateStillShowsThePhoto() async throws {
        let photo = item("a", 2025)
        let model = model([photo], authority: .hydrating)
        let (folder, key) = try folder()
        let first = Task { await open(photo.uid, in: model, key: key, folder: folder, timeout: .seconds(5)) }
        await waitForReader()
        clock.advanced = OnThisDayModel.linkRequestLifetime + .seconds(1)
        let second = Task {
            await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .seconds(5))
        }
        await waitForReader()
        first.cancel()
        #expect(await first.value == nil)
        model.update(
            library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [photo]), authority: .authoritative))
        #expect(await second.value == photo.uid)
    }

    /// A cancelled wait, for example when the area leaves the screen, leaves the link for its lifetime: an area that
    /// starts within it shows the photo, a later one shows nothing.
    @Test func aCancelledWaitLeavesTheLinkForItsLifetime() async throws {
        let photo = item("a", 2025)
        let model = model([photo], authority: .hydrating)
        let (folder, key) = try folder()
        let waiting = Task { await open(photo.uid, in: model, key: key, folder: folder, timeout: .seconds(5)) }
        await waitForReader()
        waiting.cancel()
        #expect(await waiting.value == nil)
        model.update(
            library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [photo]), authority: .authoritative))
        #expect(model.pendingLink() != nil)
        clock.advanced = OnThisDayModel.linkRequestLifetime + .seconds(1)
        #expect(await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .zero) == nil)
        #expect(model.pendingLink() == nil)
    }

    /// A wait that is cancelled before it reads the key shows nothing, also when the day is already ready; the next
    /// start of the area shows the photo.
    @Test func aCancelledWaitShowsNothingAlsoWhenTheDayIsReady() async throws {
        let photo = item("a", 2025)
        let model = model([photo])
        let (folder, key) = try folder()
        model.open(for: link(to: photo.uid, key: key))
        let gate = AsyncStream<Void>.makeStream()
        let waiting = Task {
            for await _ in gate.stream { break }
            return await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .zero)
        }
        waiting.cancel()
        gate.continuation.yield()
        #expect(await waiting.value == nil)
        #expect(await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .zero) == photo.uid)
    }

    /// A newer link while an older wait holds the older one: the older wait's cancellation does not keep the newer link
    /// alive, so the newer link expires with its own lifetime.
    @Test func aNewerLinkExpiresAfterTheOlderWaitIsCancelled() async throws {
        let first = item("a", 2025)
        let second = item("b", 2022)
        let model = model([first, second], authority: .hydrating)
        let (folder, key) = try folder()
        let older = Task { await open(first.uid, in: model, key: key, folder: folder, timeout: .seconds(5)) }
        await waitForReader()
        model.open(for: link(to: second.uid, key: key))
        older.cancel()
        #expect(await older.value == nil)
        clock.advanced = OnThisDayModel.linkRequestLifetime + .seconds(1)
        model.update(
            library: OnThisDayLibrary(
                snapshot: TimelineSnapshot(orderedItems: [first, second]), authority: .authoritative))
        #expect(await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .zero) == nil)
    }

    /// Another library of the same account replaces the earlier one: a link that waits shows nothing in it.
    @Test func anotherLibraryDiscardsTheLink() throws {
        let photo = item("a", 2025)
        let model = model([photo])
        let (_, key) = try folder()
        model.open(for: link(to: photo.uid, key: key))
        model.reset()
        model.update(
            library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [photo]), authority: .authoritative))
        #expect(model.pendingLink() == nil)
    }

    /// Only the two On This Day routes reach the area: the link to a photo opens it and waits for the area, the On
    /// This Day link only opens it, and every other route leaves it closed without a link.
    @Test func onlyTheOnThisDayRoutesOpenTheArea() throws {
        let photo = item("a", 2025)
        let (_, key) = try folder()
        for route in [AppRoute.library, .collection(.favorites), .privacySettings] {
            let model = model([photo])
            model.open(for: route)
            #expect(!model.isExpanded)
            #expect(model.pendingLink() == nil)
        }
        let plain = model([photo])
        plain.open(for: .onThisDay)
        #expect(plain.isExpanded)
        #expect(plain.pendingLink() == nil)
        let linked = model([photo])
        linked.open(for: link(to: photo.uid, key: key))
        #expect(linked.isExpanded)
        #expect(linked.pendingLink() != nil)
    }

    /// A newer link replaces the waiting one; the end of the older wait leaves the newer link in place.
    @Test func aNewerLinkStaysWhenTheOlderWaitEnds() async throws {
        let first = item("a", 2025)
        let second = item("b", 2022)
        let model = model([first, second], authority: .hydrating)
        let (folder, key) = try folder()
        let older = Task { await open(first.uid, in: model, key: key, folder: folder, timeout: .seconds(5)) }
        await waitForReader()
        model.open(for: link(to: second.uid, key: key))
        older.cancel()
        #expect(await older.value == nil)
        model.update(
            library: OnThisDayLibrary(
                snapshot: TimelineSnapshot(orderedItems: [first, second]), authority: .authoritative))
        #expect(await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .zero) == second.uid)
    }

    /// The area closes while the link it took still waits for the day: the day that becomes ready shows nothing.
    @Test func closingTheAreaDuringTheWaitShowsNothing() async throws {
        let photo = item("a", 2025)
        let model = model([photo], authority: .hydrating)
        let (folder, key) = try folder()
        model.open()
        let waiting = Task { await open(photo.uid, in: model, key: key, folder: folder, timeout: .seconds(5)) }
        await waitForReader()
        model.close()
        model.update(
            library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [photo]), authority: .authoritative))
        #expect(await waiting.value == nil)
    }

    /// A newer link ends the resolution of an older one, also when nothing cancels the older wait: the older wait
    /// shows nothing, and the newer link shows its photo.
    @Test func aNewerLinkEndsTheOlderResolution() async throws {
        let first = item("a", 2025)
        let second = item("b", 2022)
        let model = model([first, second], authority: .hydrating)
        let (folder, key) = try folder()
        let older = Task { await open(first.uid, in: model, key: key, folder: folder, timeout: .seconds(5)) }
        await waitForReader()
        model.open(for: link(to: second.uid, key: key))
        model.update(
            library: OnThisDayLibrary(
                snapshot: TimelineSnapshot(orderedItems: [first, second]), authority: .authoritative))
        #expect(await older.value == nil)
        #expect(await OnThisDayWidgetRoute.takePendingPhoto(in: model, folder: folder, timeout: .zero) == second.uid)
    }

    /// Closing the area discards a link that still waits.
    @Test func closingTheAreaDiscardsTheLink() async throws {
        let photo = item("a", 2025)
        let model = model([photo])
        let (_, key) = try folder()
        model.open()
        model.open(for: link(to: photo.uid, key: key))
        model.close()
        #expect(model.pendingLink() == nil)
    }
}
