import Foundation
import MediaByteCache
import MediaFeedCore
import PhotosCore
import Testing

@testable import TimelineCore

/// The launch refresh of a saved library: the hosts show the library activity pill while `isRefreshingAtLaunch` holds.
@MainActor @Suite struct LaunchRefreshActivityTests {
    @Test(.timeLimit(.minutes(1)))
    func aSavedLibraryOnScreenRefreshesAfterTheDelayUntilTheCurrentListingIsShown() async throws {
        let harness = Harness(repository: HeldLaunchListingRepository())
        defer { harness.removeCache() }
        let model = harness.model
        #expect(!model.isRefreshingAtLaunch, "No refresh runs before the first load")

        let loading = Task { await model.load() }
        try #require(await waitUntil { await harness.repository.isHeld }, "SETUP: the current listing is held")
        #expect(uids(model.allItems) == uids(harness.repository.savedItems), "The saved library is on screen")
        #expect(!model.isRefreshingAtLaunch, "The pill waits for the delay")
        try await harness.passTheDelay()
        #expect(model.isRefreshingAtLaunch, "A saved library on screen is not yet current")
        model.markInitialContentReady()
        #expect(model.initialLibraryLoadState.hasSettled, "The drawn saved library uncovers the window")
        #expect(model.isRefreshingAtLaunch, "Drawing the saved library does not make it current")

        await harness.repository.release()
        await loading.value
        #expect(uids(model.allItems) == uids(harness.repository.currentItems), "The current listing is shown")
        #expect(!model.isRefreshingAtLaunch, "The refresh ends with the current listing")
        await harness.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuickConfirmationNeverShowsThePill() async throws {
        let harness = Harness(repository: HeldLaunchListingRepository())
        defer { harness.removeCache() }
        let model = harness.model

        let loading = Task { await model.load() }
        try #require(await waitUntil { await harness.repository.isHeld }, "SETUP: the current listing is held")
        try #require(await harness.clock.waitForSleepCount(1), "SETUP: the delay runs")
        #expect(harness.clock.requestedSleeps == [TimelineViewModel.launchRefreshActivityDelay])
        await harness.repository.release()
        await loading.value
        #expect(harness.clock.pendingSleeps == 0, "The confirmed library ends the delay")
        harness.clock.advance(by: TimelineViewModel.launchRefreshActivityDelay)
        await Task.yield()
        #expect(!model.isRefreshingAtLaunch, "A library confirmed within the delay never shows the pill")
        await harness.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func theRefreshEndsOnlyAfterTheLastWaitingCallerContinued() async throws {
        let harness = Harness(repository: HeldLaunchListingRepository())
        defer { harness.removeCache() }
        let model = harness.model

        let first = Task { @MainActor in
            await model.load()
            return model.isRefreshingAtLaunch
        }
        try #require(await waitUntil { await harness.repository.isHeld }, "SETUP: the current listing is held")
        let second = Task { @MainActor in
            await model.load()
            return model.isRefreshingAtLaunch
        }
        try #require(
            await waitUntil { await MainActor.run { model.launchLoadWaiters == 2 } },
            "SETUP: both callers wait for the first load")
        try await harness.passTheDelay()
        await harness.repository.release()
        let observed = [await first.value, await second.value]
        // The caller that continues first still sees the refresh, so its thumbnail hand-off cannot leave a gap; the
        // caller that continues last ends it.
        #expect(Set(observed) == [false, true])
        #expect(!model.isRefreshingAtLaunch)
        #expect(await harness.repository.listings == 1, "Both callers share one first load")
        await harness.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func anotherRouteHidesTheRefreshAndAllPhotosShowsItUntilItsListingEnds() async throws {
        let harness = Harness(repository: HeldLaunchListingRepository(holdsValidation: true))
        defer { harness.removeCache() }
        let model = harness.model

        let loading = Task { await model.load() }
        try #require(
            await waitUntil { await harness.repository.isHeld }, "SETUP: the check of the saved library is held")
        try await harness.passTheDelay()
        await model.select(.tag(.favorites))
        await harness.repository.release()
        await loading.value
        #expect(await harness.repository.listings == 0, "SETUP: the first load ended before its listing")
        #expect(!model.isRefreshingAtLaunch, "Another route does not show the notice of the saved library")

        let returning = Task { await model.select(.all) }
        try #require(await waitUntil { await harness.repository.isHeld }, "SETUP: the listing of All Photos is held")
        try await harness.passTheDelay(sleeps: 2)
        #expect(model.isRefreshingAtLaunch, "All Photos shows the saved library until its listing ends")
        await harness.repository.release()
        await returning.value
        #expect(uids(model.allItems) == uids(harness.repository.currentItems))
        #expect(!model.isRefreshingAtLaunch, "The listing of All Photos confirms the library")
        await harness.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFilteredRouteOnlineAfterAnOfflineLaunchShowsNoRefresh() async throws {
        let harness = Harness(repository: HeldLaunchListingRepository(failedListings: 1))
        defer { harness.removeCache() }
        let model = harness.model

        let loading = Task { await model.load() }
        try #require(await waitUntil { await harness.repository.isHeld }, "SETUP: the offline listing is held")
        try await harness.passTheDelay()
        await harness.repository.release()
        await loading.value
        #expect(model.isRefreshingAtLaunch, "SETUP: the saved library is not current after the failed listing")

        await model.select(.tag(.favorites))
        // The connection returns: the reconnect retry and refresh read only the shown route.
        await model.retry()
        _ = await model.refreshLibraryInBackground()
        #expect(await harness.repository.listings == 1, "SETUP: no listing of the whole library ran")
        #expect(!model.isRefreshingAtLaunch, "Nothing refreshes the shown route")
        #expect(harness.clock.pendingSleeps == 0, "No pill waits to appear on the filtered route")
        await harness.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedListingKeepsTheRefreshUntilARetryListed() async throws {
        let harness = Harness(repository: HeldLaunchListingRepository(failedListings: 1))
        defer { harness.removeCache() }
        let model = harness.model

        let loading = Task { await model.load() }
        try #require(await waitUntil { await harness.repository.isHeld }, "SETUP: the current listing is held")
        try await harness.passTheDelay()
        await harness.repository.release()
        await loading.value
        #expect(uids(model.allItems) == uids(harness.repository.savedItems), "A failed refresh keeps the saved library")
        #expect(model.isRefreshingAtLaunch, "A failed listing does not make the saved library current")

        let retrying = Task { await model.retry() }
        try #require(await waitUntil { await harness.repository.isHeld }, "SETUP: the retried listing is held")
        #expect(model.isRefreshingAtLaunch, "The retried listing keeps the notice")
        await harness.repository.release()
        await retrying.value
        #expect(uids(model.allItems) == uids(harness.repository.currentItems))
        #expect(!model.isRefreshingAtLaunch, "The listing after the retry confirms the library")
        await harness.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aRetiredModelEndsTheRefresh() async throws {
        let harness = Harness(repository: HeldLaunchListingRepository())
        defer { harness.removeCache() }
        let model = harness.model

        let loading = Task { await model.load() }
        try #require(await waitUntil { await harness.repository.isHeld }, "SETUP: the current listing is held")
        try await harness.passTheDelay()
        model.cancelLoadAndCrawlStart()
        #expect(!model.isRefreshingAtLaunch, "A retired model shows no refresh")
        await harness.repository.release()
        await loading.value
        #expect(uids(model.allItems) == uids(harness.repository.savedItems), "A cancelled load publishes nothing")
        #expect(!model.isRefreshingAtLaunch, "A cancelled load does not keep the pill")
        await harness.stop()
    }

    private func uids(_ items: [PhotoItem]) -> Set<PhotoUID> { Set(items.map(\.uid)) }
}

/// A model on `repository` whose launch delay runs on a test clock.
@MainActor private struct Harness {
    let repository: HeldLaunchListingRepository
    let clock = TimelineRefreshTestClock()
    let model: TimelineViewModel
    private let feed: ThumbnailFeedCore
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init(repository: HeldLaunchListingRepository) {
        self.repository = repository
        feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
        model = TimelineViewModel(repository: repository, feed: feed)
        model.launchRefreshActivityClock = clock.dependency
    }

    /// Lets the `sleeps`-th delay of the launch refresh pass and waits until the model reports the refresh.
    func passTheDelay(sleeps: Int = 1) async throws {
        try #require(await clock.waitForSleepCount(sleeps), "SETUP: the delay runs")
        clock.advance(by: TimelineViewModel.launchRefreshActivityDelay)
        let model = model
        try #require(await waitUntil { await MainActor.run { model.isRefreshingAtLaunch } }, "SETUP: the delay passed")
    }

    func stop() async { await feed.stopPrefetch() }
    func removeCache() { try? FileManager.default.removeItem(at: directory) }
}

/// A saved library whose revision is outdated. Each listing waits until the test releases it, and so does each check of
/// the saved library with `holdsValidation`; the first `failedListings` listings fail.
private actor HeldLaunchListingRepository: PhotosRepository, LibraryChangeTokenProvider {
    private struct ListingFailure: Error {}

    nonisolated let savedItems: [PhotoItem]
    nonisolated let currentItems: [PhotoItem]
    private let holdsValidation: Bool
    private var failedListings: Int
    private(set) var isHeld = false
    private(set) var listings = 0
    private var continuation: CheckedContinuation<Void, Never>?

    init(holdsValidation: Bool = false, failedListings: Int = 0) {
        self.holdsValidation = holdsValidation
        self.failedListings = failedListings
        let date = Date(timeIntervalSince1970: 1_000)
        let saved = PhotoItem(
            uid: .init(volumeID: "fixture", nodeID: "saved"), captureTime: date, mediaType: "image/jpeg")
        let added = PhotoItem(
            uid: .init(volumeID: "fixture", nodeID: "added"), captureTime: date.addingTimeInterval(60),
            mediaType: "image/jpeg")
        savedItems = [saved]
        currentItems = [saved, added]
    }

    func cachedTimelineSnapshot() async -> CachedTimelineSnapshot? {
        CachedTimelineSnapshot(sections: [section(savedItems)], validationToken: "saved")
    }

    func launchValidationToken(for snapshot: CachedTimelineSnapshot) async throws -> String {
        if holdsValidation { await hold() }
        return "current"
    }

    func libraryChangeToken() async throws -> String { "current" }

    func loadTimeline() async throws -> [TimelineSection] { try await loadTimelineSnapshot().sections }

    func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
        listings += 1
        await hold()
        if failedListings > 0 {
            failedListings -= 1
            throw ListingFailure()
        }
        return TimelineLoadSnapshot(sections: [section(currentItems)], validationToken: "current")
    }

    /// Lets the one held call continue. Every later call holds again.
    func release() {
        isHeld = false
        continuation?.resume()
        continuation = nil
    }

    private func hold() async {
        isHeld = true
        await withCheckedContinuation { continuation = $0 }
    }

    private func section(_ items: [PhotoItem]) -> TimelineSection {
        TimelineSection(id: "all", date: items[0].captureTime, title: "", items: items)
    }
}
