import MediaByteCache
import MediaCache
import PhotosCore
import TimelineCore
import XCTest

@testable import TimelineFeature

final class UploadRefreshAndInteractionTests: XCTestCase {
    @MainActor
    func testManualRefreshReloadsAndDeduplicatesTimeline() async {
        let old = photo("old", seconds: 1)
        let new = photo("new", seconds: 2)
        let repository = RefreshRepository(timelines: [
            [section([old])],
            [section([old, new, new])],
        ])
        let model = TimelineViewModel(repository: repository, feed: makeFeed().feedCore)

        await model.load()
        XCTAssertEqual(model.allItems.map(\.uid), [old.uid])
        let initialRevision = model.wholeLibraryRevision

        let result = await model.refreshLibrary()
        XCTAssertEqual(result.timelineCountBefore, 1)
        XCTAssertEqual(result.timelineCountAfter, 2)
        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(result.addedUIDs, [new.uid])
        XCTAssertEqual(model.allItems.map(\.uid), [old.uid, new.uid])
        XCTAssertEqual(model.wholeLibraryUIDs, [old.uid, new.uid])
        XCTAssertEqual(model.wholeLibraryRevision, initialRevision + 1)
        XCTAssertEqual(repository.loadCount, 2)
    }

    @MainActor
    func testRefreshAfterUploadFindsUploadedUID() async {
        let uploaded = photo("uploaded", seconds: 2)
        let repository = RefreshRepository(timelines: [
            [section([])],
            [section([uploaded])],
        ])
        let model = TimelineViewModel(repository: repository, feed: makeFeed().feedCore)

        await model.load()
        let result = await model.refreshAfterUpload(uploadedUID: uploaded.uid)

        XCTAssertTrue(result.found)
        XCTAssertEqual(result.foundItem?.uid, uploaded.uid)
        XCTAssertEqual(result.filterDescription, "all")
        XCTAssertEqual(result.addedUIDs, [uploaded.uid])
    }

    func testTimelineContentUnchangedHelper() {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let sections = [section([a, b])]
        // Identical flattened content is unchanged.
        XCTAssertTrue(TimelineViewModel.timelineContentUnchanged(sections, vs: [a, b]))
        // A different count, a reorder, a removed item, or an appended item changes the result.
        XCTAssertFalse(TimelineViewModel.timelineContentUnchanged(sections, vs: [a]))
        XCTAssertFalse(TimelineViewModel.timelineContentUnchanged(sections, vs: [b, a]))
        XCTAssertFalse(TimelineViewModel.timelineContentUnchanged(sections, vs: [a, b, photo("c", seconds: 3)]))
        // The same items regrouped into two sections still flatten to an equal result.
        XCTAssertTrue(TimelineViewModel.timelineContentUnchanged([section([a]), section([b])], vs: [a, b]))
    }

    @MainActor
    func testUnchangedAllRefreshDoesNotReassignOrRestartPrefetch() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let repository = RefreshRepository(timelines: [[section([a, b])], [section([a, b])]])
        let model = TimelineViewModel(repository: repository, feed: makeFeed().feedCore)
        await model.load()

        PhotoDiagnostics.shared.resetForTests()
        let result = await model.refreshLibrary()  // fresh content identical to what's shown

        XCTAssertEqual(PhotoDiagnostics.shared.counter("timeline.refresh.unchangedSkip"), 1)
        XCTAssertEqual(PhotoDiagnostics.shared.counter("timeline.refresh.applied"), 0)
        XCTAssertEqual(result.timelineCountBefore, 2)
        XCTAssertEqual(result.timelineCountAfter, 2)
        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(model.allItems.map(\.uid), [a.uid, b.uid])
    }

    @MainActor
    func testChangedAllRefreshAppliesExactlyOnce() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let repository = RefreshRepository(timelines: [[section([a])], [section([a, b])]])
        let model = TimelineViewModel(repository: repository, feed: makeFeed().feedCore)
        await model.load()

        PhotoDiagnostics.shared.resetForTests()
        let result = await model.refreshLibrary()  // content changed (b appeared)

        XCTAssertEqual(PhotoDiagnostics.shared.counter("timeline.refresh.applied"), 1)
        XCTAssertEqual(PhotoDiagnostics.shared.counter("timeline.refresh.unchangedSkip"), 0)
        XCTAssertEqual(model.allItems.map(\.uid), [a.uid, b.uid])
        XCTAssertEqual(result.addedUIDs, [b.uid])
    }

    @MainActor
    func testFirstAuthoritativeInventoryDoesNotReportWholeLibraryAsNew() async {
        let a = photo("a", seconds: 1)
        let model = TimelineViewModel(
            repository: RefreshRepository(timelines: [[section([a])]]),
            feed: makeFeed().feedCore
        )

        await model.load()

        XCTAssertEqual(model.takeInitialAuthoritativeAddedUIDs(), [])
    }

    @MainActor
    func testSlowAllRefreshDoesNotClobberSelectedFilteredRoute() async {
        let a = photo("a", seconds: 1)
        let rawItem = photo("raw", seconds: 5)
        let repository = RefreshRepository(timelines: [[section([a])], [section([a])]])
        let library = FakeLibrary(sections: [section([rawItem])])
        let model = TimelineViewModel(repository: repository, feed: makeFeed().feedCore, library: library)
        await model.load()

        // Kick a slow `.all` refresh, then switch to a filtered route before it finishes; the stale `.all`
        // result must not overwrite the newly-selected route.
        repository.loadDelayMs = 120
        async let refresh: Void = { _ = await model.refreshLibrary() }()
        await model.select(.tag(.raw))
        _ = await refresh

        XCTAssertEqual(model.filter, .tag(.raw))
        XCTAssertEqual(model.allItems.map(\.uid), [rawItem.uid])  // filtered route intact, not clobbered by All
    }

    @MainActor
    func testPendingInventoryVisibilityIsExposedAsRetryableConvergence() async {
        let model = TimelineViewModel(repository: PendingVisibilityRepository(), feed: makeFeed().feedCore)

        let result = await model.refreshLibrary()

        XCTAssertEqual(result.failureReason, .pendingInventoryVisibility)
        XCTAssertNotNil(result.errorMessage)
    }

    @MainActor
    func testGenuineRefreshFailureRemainsTerminal() async {
        let model = TimelineViewModel(repository: TerminalFailureRepository(), feed: makeFeed().feedCore)

        let result = await model.refreshLibrary()

        XCTAssertEqual(result.failureReason, .other)
        XCTAssertEqual(result.errorMessage, "terminal refresh failure")
    }

    /// A background refresh (remote change, backup upload) never replaces the grid. With nothing loaded the grid keeps
    /// its loading state, and the next refresh tries again.
    @MainActor
    func testFailedBackgroundRefreshWithNothingLoadedKeepsTheLoadingState() async {
        for error: any Error in [TerminalRefreshError(), PendingVisibilityError(), ScopeLossError()] {
            let model = TimelineViewModel(repository: FailingRefreshRepository(error: error), feed: makeFeed().feedCore)

            _ = await model.refreshLibraryInBackground()

            guard case .loading = model.state else {
                XCTFail("A failed background refresh must leave the loading state alone: \(error)")
                continue
            }
        }
    }

    /// A refresh that the person starts (menu refresh, refresh after a manual upload) is awaited: with nothing loaded
    /// its failure shows the failed library, with its title and Try again and no technical text.
    @MainActor
    func testFailedRefreshThatAPersonStartedShowsTheFailedLibraryWhenNothingIsLoaded() async {
        let started: [(String, @MainActor (TimelineViewModel) async -> TimelineRefreshResult)] = [
            ("menu refresh", { await $0.refreshLibrary() }),
            ("refresh after a manual upload", { await $0.refreshAfterUpload(uploadedUID: nil) }),
        ]
        for (name, refresh) in started {
            let model = TimelineViewModel(repository: TerminalFailureRepository(), feed: makeFeed().feedCore)

            let result = await refresh(model)

            XCTAssertEqual(result.failureReason, .other, name)
            guard case .failed(let message, _) = model.state else {
                XCTFail("\(name): a refresh that a person waits for shows its failure")
                continue
            }
            XCTAssertEqual(
                message, "", "\(name): the text of an error that the app did not word never reaches the screen")
        }
    }

    @MainActor
    func testFailedRefreshKeepsTheLoadedGridAndTheNextRefreshRecovers() async {
        let shown = photo("shown", seconds: 1)
        let added = photo("added", seconds: 2)
        let repository = FailingRefreshRepository(
            error: TerminalRefreshError(),
            steps: [.sections([section([shown])]), .fail, .sections([section([shown, added])])])
        let model = TimelineViewModel(repository: repository, feed: makeFeed().feedCore)
        await model.load()

        let failed = await model.refreshLibrary()
        XCTAssertEqual(failed.failureReason, .other)
        XCTAssertEqual(model.allItems.map(\.uid), [shown.uid])

        let recovered = await model.refreshLibrary()
        XCTAssertNil(recovered.failureReason)
        XCTAssertEqual(model.allItems.map(\.uid), [shown.uid, added.uid])
    }

    @MainActor
    func testScopeLossDuringRefreshRequestsBackendRecovery() async {
        let model = TimelineViewModel(repository: ScopeLossRepository(), feed: makeFeed().feedCore)

        let result = await model.refreshLibrary()

        XCTAssertEqual(result.failureReason, .scopeAccessLost)
    }

    @MainActor
    func testScopeLossAfterUploadDoesNotWarmTheRetiredThumbnailFeed() async {
        let loader = RecordingThumbnailLoader()
        let feed = makeFeed(loader: loader)
        let uploadedUID = PhotoUID(volumeID: "scope-volume", nodeID: "scope-upload")
        let model = TimelineViewModel(repository: ScopeLossRepository(), feed: feed.feedCore)

        let result = await model.refreshAfterUpload(uploadedUID: uploadedUID)
        await feed.stopPrefetch()
        let loaderRequestCount = await loader.requestCount
        let hasPendingWork = await feed.feedCore.hasPendingThumbnailWork()

        XCTAssertEqual(result.failureReason, .scopeAccessLost)
        XCTAssertFalse(hasPendingWork)
        XCTAssertEqual(loaderRequestCount, 0)
    }

    @MainActor
    func testFilteredRefreshRoutesPreserveTypedScopeLoss() async {
        let filters: [PhotoFilter] = [
            .tag(.raw),
            .album(id: "scope-album", title: "Scope Album"),
            .trash,
        ]

        for filter in filters {
            let model = TimelineViewModel(
                repository: RefreshRepository(timelines: [[section([])]]),
                feed: makeFeed().feedCore,
                library: ScopeLossLibrary()
            )
            await model.load()
            await model.select(filter)

            let result = await model.refreshLibrary()

            XCTAssertEqual(result.failureReason, .scopeAccessLost, "route: \(filter)")
        }
    }

    @MainActor
    func testScopeLossDuringInitialLoadIsExposedToHost() async {
        let model = TimelineViewModel(repository: ScopeLossRepository(), feed: makeFeed().feedCore)

        await model.load()

        XCTAssertEqual(model.initialLoadFailureReason, .scopeAccessLost)
    }

    @MainActor
    func testMapProjectionUsesWholeLibraryIndexAcrossRouteMutations() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let c = photo("c", seconds: 3)
        let all = [section([a, b, c])]
        let model = TimelineViewModel(
            repository: RefreshRepository(timelines: [all]),
            feed: makeFeed().feedCore,
            library: FakeLibrary(sections: [section([c])])
        )
        await model.load()
        await model.select(.tag(.raw))

        XCTAssertEqual(model.allItems.map(\.uid), [c.uid])
        XCTAssertEqual(model.allLibraryItems(matching: [b.uid, a.uid]).map(\.uid), [a.uid, b.uid])
        XCTAssertEqual(model.allLibraryItem(matching: b.uid), b)

        await model.commitTrash([b])
        XCTAssertEqual(model.allLibraryItems(matching: [a.uid, b.uid, c.uid]).map(\.uid), [a.uid, c.uid])

        await model.commitRestore([b])
        XCTAssertEqual(model.wholeLibraryItemsForViewer.map(\.uid), [a.uid, b.uid, c.uid])
    }

    @MainActor
    func testOverlappingTrashAndRestoreBothReachTheLibrary() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let c = photo("c", seconds: 3)
        let all = [section([a, b, c])]
        let model = TimelineViewModel(
            repository: RefreshRepository(timelines: [all]),
            feed: makeFeed().feedCore,
            library: FakeLibrary(sections: all)
        )
        await model.load()
        await model.commitTrash([b])
        for _ in 0..<20 {
            // The person trashes one photo and restores another before the first change is shown.
            async let trashed: Void = model.commitTrash([c])
            async let restored: Void = model.commitRestore([b])
            _ = await (trashed, restored)
            XCTAssertEqual(model.wholeLibraryUIDs, [a.uid, b.uid], "an earlier change must not overwrite a later one")
            await model.commitRestore([c])
            await model.commitTrash([b])
        }
    }

    @MainActor
    func testTrashFromAlbumUpdatesWholeLibraryAndRejectsStaleRefreshes() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let stale = [section([a, b])]
        let model = TimelineViewModel(
            repository: RefreshRepository(timelines: [stale, stale]),
            feed: makeFeed().feedCore,
            library: FakeLibrary(sections: stale)
        )
        await model.load()
        await model.select(.album(id: "album", title: "Album"))

        await model.commitTrash([b])
        XCTAssertEqual(model.wholeLibraryUIDs, [a.uid])

        await model.select(.all)
        XCTAssertEqual(model.allItems.map(\.uid), [a.uid], "a stale All Photos response must not resurrect trash")
        await model.select(.album(id: "album", title: "Album"))
        XCTAssertEqual(model.allItems.map(\.uid), [a.uid], "cached and freshly loaded album routes must agree")
        let switching = TimelineViewModel(
            repository: RefreshRepository(timelines: [stale, [section([b])]]),
            feed: makeFeed().feedCore, library: FakeLibrary(sections: stale))
        await switching.load()
        await switching.select(.album(id: "album", title: "Album"))
        await switching.select(.smartCollection(.pets))
        XCTAssertEqual(switching.allItems.map(\.uid), [a.uid, b.uid], "a collection reuses the loaded library")
    }

    @MainActor
    func testRestoreReinsertsAllPhotosAndSuppressesStaleTrashResponse() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let stale = [section([a, b])]
        let model = TimelineViewModel(
            repository: RefreshRepository(timelines: [stale, stale]),
            feed: makeFeed().feedCore,
            library: FakeLibrary(sections: stale)
        )
        await model.load()
        await model.commitTrash([b])
        await model.select(.trash)

        await model.commitRestore([b])
        XCTAssertFalse(model.allItems.contains { $0.uid == b.uid })
        XCTAssertEqual(model.wholeLibraryUIDs, [a.uid, b.uid])

        await model.select(.all)
        XCTAssertEqual(model.allItems.map(\.uid), [a.uid, b.uid])
        await model.select(.trash)
        XCTAssertFalse(model.allItems.contains { $0.uid == b.uid }, "a stale Trash response must not resurrect restore")
    }

    @MainActor
    func testInFlightFilteredLoadCannotResurrectCommittedTrash() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let stale = [section([a, b])]
        let model = TimelineViewModel(
            repository: RefreshRepository(timelines: [stale]),
            feed: makeFeed().feedCore,
            library: FakeLibrary(sections: stale, delay: .milliseconds(120))
        )
        await model.load()

        let switchRoute = Task { await model.select(.tag(.raw)) }
        try? await Task.sleep(for: .milliseconds(20))
        await model.commitTrash([b])
        await switchRoute.value

        XCTAssertEqual(model.allItems.map(\.uid), [a.uid])
    }

    @MainActor
    func testTrashByIdentityHidesAPhotoThatNoListingShowedYet() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let model = TimelineViewModel(
            repository: RefreshRepository(timelines: [[section([a])], [section([a, b])]]),
            feed: makeFeed().feedCore
        )
        await model.load()

        await model.commitTrash(uids: [b.uid])
        await model.refreshLibrary()

        XCTAssertEqual(model.allItems.map(\.uid), [a.uid], "a later listing must not show the trashed photo")
    }

    @MainActor
    func testTrashByIdentityGivesRecentlyDeletedTheKnownPhotosInTimelineOrder() async {
        let a = photo("a", seconds: 1)
        let b = photo("b", seconds: 2)
        let c = photo("c", seconds: 3)
        let d = photo("d", seconds: 4)
        let unknown = photo("unknown", seconds: 5)
        let model = TimelineViewModel(
            repository: RefreshRepository(timelines: [[section([a, b, c, d])]]),
            feed: makeFeed().feedCore,
            library: FakeLibrary(sections: [section([d])])
        )
        await model.load()
        await model.select(.trash)
        XCTAssertEqual(model.allItems.map(\.uid), [d.uid])

        await model.commitTrash(uids: [c.uid, unknown.uid, a.uid])

        XCTAssertEqual(model.wholeLibraryUIDs, [b.uid, d.uid], "known photos leave All Photos only")
        XCTAssertEqual(
            model.allItems.map(\.uid), [a.uid, c.uid, d.uid],
            "Recently Deleted gets exactly the known photos, in timeline order, and not the unknown identity")
    }
}

@MainActor private func makeFeed(
    loader: any ThumbnailBatchLoader = EmptyThumbnailLoader()
) -> ThumbnailFeed {
    let namespace = "tests-refresh-\(UUID().uuidString)"
    let root = timelineFeatureTestCacheRoot("upload-refresh")
    return ThumbnailFeed(
        cache: ThumbnailCache(namespace: namespace, rootDirectory: root), loader: loader)
}

private func photo(_ id: String, seconds: TimeInterval) -> PhotoItem {
    PhotoItem(
        uid: PhotoUID(volumeID: "vol", nodeID: id),
        captureTime: Date(timeIntervalSince1970: seconds),
        mediaType: "image/jpeg")
}

private func section(_ items: [PhotoItem]) -> TimelineSection {
    TimelineSection(id: "all", date: items.first?.captureTime ?? .distantPast, title: "", items: items)
}

private final class RefreshRepository: PhotosRepository, @unchecked Sendable {
    private let lock = NSLock()
    private var timelines: [[TimelineSection]]
    private var _loadCount = 0
    private var _cachedCount = 0
    private var _loadDelayMs = 0

    init(timelines: [[TimelineSection]]) {
        self.timelines = timelines
    }

    func loadTimeline() async throws -> [TimelineSection] {
        let delay = lock.withLock { _loadDelayMs }
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        return lock.withLock {
            _loadCount += 1
            if timelines.count > 1 {
                return timelines.removeFirst()
            }
            return timelines.first ?? []
        }
    }

    func cachedTimeline() async -> [TimelineSection]? {
        lock.withLock { _cachedCount += 1 }
        return nil
    }

    var loadCount: Int { lock.withLock { _loadCount } }
    var loadDelayMs: Int {
        get { lock.withLock { _loadDelayMs } }
        set { lock.withLock { _loadDelayMs = newValue } }
    }
}

private struct PendingVisibilityRepository: PhotosRepository {
    func loadTimeline() async throws -> [TimelineSection] {
        throw PendingVisibilityError()
    }
}

private struct PendingVisibilityError: LocalizedError, TimelineInventoryConvergenceError {
    var errorDescription: String? { "inventory is still converging" }
}

private struct TerminalFailureRepository: PhotosRepository {
    func loadTimeline() async throws -> [TimelineSection] {
        throw TerminalRefreshError()
    }
}

private struct TerminalRefreshError: LocalizedError {
    var errorDescription: String? { "terminal refresh failure" }
}

private struct ScopeLossRepository: PhotosRepository {
    func loadTimeline() async throws -> [TimelineSection] {
        throw ScopeLossError()
    }
}

private struct ScopeLossError: LibraryChangeTerminalError {}

/// Plays its steps in order, then throws `error` for every further load.
private final class FailingRefreshRepository: PhotosRepository, @unchecked Sendable {
    enum Step {
        case sections([TimelineSection])
        case fail
    }

    private let lock = NSLock()
    private let error: any Error
    private var steps: [Step]

    init(error: any Error, steps: [Step] = []) {
        self.error = error
        self.steps = steps
    }

    func loadTimeline() async throws -> [TimelineSection] {
        let step = lock.withLock { steps.isEmpty ? Step.fail : steps.removeFirst() }
        switch step {
        case .sections(let sections): return sections
        case .fail: throw error
        }
    }
}

private struct ScopeLossLibrary: PhotoLibraryProvider {
    func timeline(filter: PhotoFilter) async throws -> [TimelineSection] {
        throw ScopeLossError()
    }
}

private final class FakeLibrary: PhotoLibraryProvider, @unchecked Sendable {
    private let sections: [TimelineSection]
    private let delay: Duration?
    init(sections: [TimelineSection], delay: Duration? = nil) {
        self.sections = sections
        self.delay = delay
    }
    func timeline(filter: PhotoFilter) async throws -> [TimelineSection] {
        if let delay { try await Task.sleep(for: delay) }
        return sections
    }
}

private actor EmptyThumbnailLoader: ThumbnailBatchLoader {
    func loadThumbnails(
        for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult { .delivered }
}

private actor RecordingThumbnailLoader: ThumbnailBatchLoader {
    private(set) var requestCount = 0

    func loadThumbnails(
        for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult {
        requestCount += uids.count
        return .delivered
    }
}
