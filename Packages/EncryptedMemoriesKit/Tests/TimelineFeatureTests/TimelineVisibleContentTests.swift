import AppKit
import Foundation
import GridCore
import MediaByteCache
import MediaCache
import PhotosCore
import SwiftUI
import Testing

@testable import TimelineCore
@testable import TimelineFeature

@MainActor
@Suite(.serialized) struct TimelineVisibleContentTests {
    @Test func aCoveredTimelineCannotChangeTheVisibleGridSelection() {
        let feed = makeVisibleContentFeed()
        let model = TimelineViewModel(repository: VisibleContentRepository(timelines: []), feed: feed.feedCore)
        let mapPhoto = photo("map", month: 1).uid
        let libraryPhoto = photo("library", month: 2).uid
        var route = PhotoFilter.map
        var selected: Set = [mapPhoto]
        let view = TimelineView(
            model: model, feed: feed,
            allowsSelectionUpdates: { route.hasTimeline },
            onSelectionChange: { selected = $0 },
            onProjection: { selected = TimelineSnapshot.retainedSelection(selected, in: $0) })

        view.onProjection(TimelineSnapshot())
        #expect(selected == [mapPhoto])
        view.onSelectionChange([libraryPhoto])
        #expect(selected == [mapPhoto])

        route = .all
        view.onSelectionChange([libraryPhoto])
        #expect(selected == [libraryPhoto])
        view.onProjection(TimelineSnapshot())
        #expect(selected.isEmpty)
    }

    #if DEBUG
        @Test(.timeLimit(.minutes(1)))
        func aLaterPageFailureReplacesTheNativeGridAndRetryStartsWithOnlyNewRows() async throws {
            _ = NSApplication.shared
            let failedItems = (0..<10).map { photo("failed-\($0)", month: 1) }
            let retryItems = (0..<10).map { photo("retry-\($0)", month: 1) }
            let repository = RetryingProvisionalRepository(first: [section(failedItems)], second: [section(retryItems)])
            let feed = makeVisibleContentFeed()
            let album = PhotoFilter.album(id: "visible-content-album", title: "Album")
            let model = TimelineViewModel(
                repository: repository, feed: feed.feedCore,
                library: VisibleContentLibrary(timelines: [album: [[section(retryItems)]]]))
            let proxy = GridProxy<PhotoUID>()
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let root = NSHostingView(rootView: TimelineView(model: model, feed: feed, proxy: proxy))
            window.contentView = root
            window.orderFront(nil)
            defer {
                window.orderOut(nil)
                window.contentView = nil
            }
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            func host() -> MetalGridScrollHost? {
                descendants(window.contentView ?? root).compactMap { $0 as? MetalGridScrollHost }.first
            }
            func waitUntil(_ condition: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(10)
                while ContinuousClock.now < deadline {
                    window.contentView?.layoutSubtreeIfNeeded()
                    if condition() { return }
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(
                    condition(),
                    "C7 state: \(model.initialLibraryLoadState), host: \(host() != nil), root: \(root.bounds)")
            }
            let loading = Task { await model.load() }
            var retry: Task<Void, Never>?
            do {
                try await waitUntil { model.isProvisionalPresentation && host() != nil }
                // This C7 probe starts after a presentable frame; C5 tests the frame-readiness boundary separately.
                model.markInitialContentReady()
                #expect(model.initialLibraryLoadState.isContentReady)
                #expect(Set(model.gridItems.map(\.uid)) == Set(failedItems.map(\.uid)))
                #expect(model.isProvisionalPresentation)
                #expect(!model.initialLibraryLoadState.hasSettled)
                await repository.release(read: 1)
                await loading.value
                #expect(model.gridItems.isEmpty)
                #expect(model.currentSections.isEmpty)
                #expect(model.allItems.isEmpty)
                #expect(!model.isProvisionalPresentation)
                #expect(model.initialLibraryLoadState.failure?.retryable == true)
                #expect(model.initialLibraryChangeToken == "")
                #expect(model.wholeLibraryInventoryAuthority == .hydrating)
                #expect(!model.initialLibraryLoadState.isCompletelyEmpty)
                if case .failed(_, retryable: true) = model.gridState {
                } else {
                    Issue.record("The existing error cover replaces the provisional grid")
                }
                try await waitUntil { host() == nil }
                let next = Task { await model.retry() }
                retry = next
                try await waitUntil { model.isProvisionalPresentation && host() != nil }
                #expect(model.initialLibraryLoadState.failure == nil, "Retry removes the previous failure cover")
                #expect(model.initialLibraryLoadState.knownCount == 10)
                #expect(!model.initialLibraryLoadState.hasSettled)
                #expect(Set(model.gridItems.map(\.uid)) == Set(retryItems.map(\.uid)))
                #expect(Set(model.gridItems.map(\.uid)).isDisjoint(with: Set(failedItems.map(\.uid))))
                #expect(model.allItems.isEmpty)
                #expect(model.currentSections.isEmpty)
                #expect(model.wholeLibraryInventoryAuthority == .hydrating)
                #expect(await repository.readCount == 2)
                await repository.release(read: 2)
                await next.value
                #expect(Set(model.allItems.map(\.uid)) == Set(retryItems.map(\.uid)))
                #expect(model.wholeLibraryInventoryAuthority == .authoritative)
                #expect(model.initialLibraryChangeToken == "retry-complete")

                let target = retryItems[0].uid
                let excluded = retryItems[1].uid
                func isShown(_ uid: PhotoUID) -> Bool {
                    proxy.showsDeletionTargets && proxy.containsItem?(uid) == true
                }
                var toolbar = Set<PhotoUID>()
                root.rootView = TimelineView(
                    model: model, feed: feed, proxy: proxy, selectionMode: true, onSelectionChange: { toolbar = $0 })
                try await waitUntil { host()?.coordinator.selectionMode == true }
                let grid = try #require(host())
                func click(_ uid: PhotoUID, modifiers: GridClickModifiers = []) throws {
                    let grid = try #require(host())
                    let rect = try #require(grid.coordinator.cellContentRect(forUID: uid))
                    grid.onCellClick?(CGPoint(x: rect.midX, y: rect.midY), 1, modifiers)
                }
                try click(target)
                try click(excluded)
                try #require(toolbar == [target, excluded])
                // Adding the selection to an album ends selection before the next filter is applied.
                toolbar.removeAll()
                root.rootView = TimelineView(
                    model: model, feed: feed, proxy: proxy, onSelectionChange: { toolbar = $0 })
                try await waitUntil { !grid.coordinator.selectionMode }
                #expect(grid.coordinator.selectedUIDs.isEmpty)

                // A page switch ends even a pointer selection that overlaps the new collection.
                try click(target)
                try click(excluded, modifiers: .command)
                try #require(toolbar == [target, excluded])
                toolbar.removeAll()
                let collection = ShownSmartCollection(id: .pets, content: .photos([target], isComplete: true))
                var selected: Set = [target, excluded]
                root.rootView = TimelineView(
                    model: model, feed: feed, proxy: proxy, routeScrollGeneration: 1, collection: collection,
                    onSelectionChange: { toolbar = $0 },
                    onProjection: { selected = TimelineSnapshot.retainedSelection(selected, in: $0) })
                try await waitUntil { isShown(target) && !isShown(excluded) }
                #expect(grid.coordinator.selectedUIDs.isEmpty)
                #expect(toolbar.isEmpty, "A new page must not arm Delete for a previous selection")
                #expect(selected == [target])
                #expect(PhotoDeletionPolicy.allows([target], shown: isShown))
                #expect(!PhotoDeletionPolicy.allows([target, excluded], shown: isShown))

                try click(target)
                try #require(toolbar == [target])
                proxy.clearSelection?()
                #expect(grid.coordinator.selectedUIDs.isEmpty)
                #expect(toolbar.isEmpty)

                // The picker can already show Years while a search still shows individual photos.
                var mode = TimelineTemporalMode.allPhotos
                func endSelection() {
                    proxy.clearSelection?()
                    toolbar.removeAll()
                }
                func surface(_ query: String, person: Int64? = nil, pending: Bool = false) -> some View {
                    let browsing = mode.showsBrowser(
                        for: .all, searchText: query, hasPerson: person != nil, refinement: .all)
                    return Group {
                        if browsing {
                            Color.clear
                        } else {
                            TimelineView(
                                model: model, feed: feed, proxy: proxy, searchText: query,
                                isSearchPending: pending,
                                semanticMatches: query.isEmpty ? nil : PhotoSearchMatches(rankedUIDs: [target]),
                                requiredUIDs: person == nil ? nil : [target], pickedPerson: person,
                                onSelectionChange: { toolbar = $0 },
                                onProjection: { toolbar = TimelineSnapshot.retainedSelection(toolbar, in: $0) })
                        }
                    }
                    .endSelectionOnPageChange(browsing: browsing, person: person, perform: endSelection)
                }
                let detail = NSHostingView(rootView: surface("beach"))
                window.contentView = detail
                try await waitUntil { isShown(target) && !isShown(excluded) && host() != nil }
                for destination in [TimelineTemporalMode.years, .months] {
                    if destination == .years {
                        mode = destination
                        detail.rootView = surface("beach")
                    }
                    try click(target)
                    try #require(toolbar == [target])
                    mode = destination
                    detail.rootView = surface("")
                    try await waitUntil { host() == nil }
                    #expect(toolbar.isEmpty)
                    mode = .allPhotos
                    detail.rootView = surface("")
                    try await waitUntil { host() != nil && isShown(target) && isShown(excluded) }
                    #expect(toolbar.isEmpty, "Returning to the grid must not arm Delete for an unmarked photo")
                }
                // Picking another person replaces the grid even if the same photo belongs to both results.
                for person: Int64 in [1, 2] {
                    try click(target)
                    try #require(toolbar == [target])
                    detail.rootView = surface("", person: person, pending: true)
                    try await waitUntil { host() == nil }
                    detail.rootView = surface("", person: person)
                    try await waitUntil { host() != nil && isShown(target) && !isShown(excluded) }
                    #expect(host()?.coordinator.selectedUIDs.isEmpty == true)
                    #expect(toolbar.isEmpty, "A new person result must not arm Delete for an unmarked photo")
                }
                window.contentView = root

                let names = AsyncStream<PhotoNameIndex>.makeStream()
                defer { names.continuation.finish() }
                func search(selecting: Bool) -> TimelineFeature.TimelineView {
                    TimelineView(
                        model: model, feed: feed, proxy: proxy, searchText: "Strand.jpg", selectionMode: selecting,
                        metadataProvider: DelayedNames(index: names.stream),
                        onProjection: { selected = TimelineSnapshot.retainedSelection(selected, in: $0) })
                }
                root.rootView = search(selecting: false)
                try await waitUntil { !proxy.showsDeletionTargets }
                root.rootView = search(selecting: true)
                try await waitUntil { host() == nil || host()?.coordinator.selectionMode == true }
                #expect(selected == [target])
                names.continuation.yield(PhotoNameIndex(names: [target: "Strand.jpg"], revision: 1))
                try await waitUntil { isShown(target) && !isShown(excluded) }
                #expect(selected == [target], "A matching photo stays selected while its file name loads")

                func favoriteSearch(_ favorites: Set<PhotoUID>) -> TimelineFeature.TimelineView {
                    TimelineView(
                        model: model, feed: feed, proxy: proxy, searchText: "favorites",
                        favoriteUIDs: favorites,
                        onProjection: { selected = TimelineSnapshot.retainedSelection(selected, in: $0) })
                }
                root.rootView = favoriteSearch([target, excluded])
                try await waitUntil { isShown(target) && isShown(excluded) }
                let favoriteGrid = try #require(host())
                root.rootView = favoriteSearch([target])
                root.layoutSubtreeIfNeeded()
                root.rootView = favoriteSearch([excluded])
                try await waitUntil { isShown(excluded) && !isShown(target) }
                #expect(host() === favoriteGrid)
                #expect(selected.isEmpty)

                await model.select(album)
                root.rootView = TimelineView(
                    model: model, feed: feed, proxy: proxy, searchText: "beach",
                    semanticMatches: PhotoSearchMatches(rankedUIDs: [excluded]))
                try await waitUntil { isShown(excluded) && !isShown(target) }
                #expect(PhotoDeletionPolicy.allows([excluded], shown: isShown))
                #expect(!PhotoDeletionPolicy.allows([target, excluded], shown: isShown))
            } catch {
                model.cancelLoadAndCrawlStart()
                retry?.cancel()
                await repository.release(read: 1)
                await repository.release(read: 2)
                await loading.value
                await retry?.value
                await feed.stopPrefetch()
                throw error
            }
            await feed.stopPrefetch()
        }
    #endif

    @Test func slowAllLoadDoesNotClobberSelectedFilter() async {
        let all = photo("all-after-delay", month: 1)
        let favorite = photo("favorite-selected", month: 1)
        let favoriteFilter = PhotoFilter.tag(.favorites)
        let model = TimelineViewModel(
            repository: VisibleContentRepository(
                timelines: [[section([all])]],
                cachedDelay: .milliseconds(120)
            ),
            feed: makeVisibleContentFeed().feedCore,
            library: VisibleContentLibrary(timelines: [favoriteFilter: [[section([favorite])]]])
        )

        let initialAllLoad = Task { await model.load() }
        try? await Task.sleep(for: .milliseconds(20))

        await model.select(favoriteFilter)
        await initialAllLoad.value

        #expect(model.allItems.map(\.uid) == [favorite.uid])
        #expect(model.currentSections.flatMap(\.items).map(\.uid) == [favorite.uid])
    }

    @Test func renderedCachedTimelineIsPresentableWhileAuthoritativeRefreshContinues() async {
        let cached = [photo("cached-later", month: 2), photo("cached-earlier", month: 1)]
        let remote = [photo("remote-later", month: 3), photo("remote-earlier", month: 1)]
        let repository = ControlledStartupRepository(
            cached: [section(cached)],
            remote: [section(remote)]
        )
        let model = TimelineViewModel(
            repository: repository,
            feed: makeVisibleContentFeed().feedCore
        )

        let load = Task { await model.load() }
        await repository.waitUntilRemoteRequested()
        let concurrentLoad = Task { await model.load() }

        #expect(model.allItems == cached)
        #expect(model.initialLibraryLoadState == .loadingContent(count: 2, usingCachedInventory: true))
        model.markInitialContentReady()
        #expect(
            model.initialLibraryLoadState == .contentReady(count: 2),
            "a fully rendered non-empty cache must not wait behind network validation")

        await repository.releaseRemote()
        await load.value
        await concurrentLoad.value
        #expect(model.initialLibraryLoadState == .contentReady(count: 2))
        #expect(model.allItems == remote)
        #expect(model.wholeLibraryTimeline.items == Array(remote.reversed()))
        #expect(
            await repository.remoteRequestCount == 1,
            "transient duplicate SwiftUI hosts must share one authoritative startup request")
    }

    @Test func cachedEmptyTimelineWaitsForAuthoritativeNonemptyViewport() async {
        let remote = photo("remote-after-empty", month: 1)
        let repository = ControlledStartupRepository(
            cached: [],
            remote: [section([remote])]
        )
        let model = TimelineViewModel(repository: repository, feed: makeVisibleContentFeed().feedCore)

        let load = Task { await model.load() }
        await repository.waitUntilRemoteRequested()

        #expect(model.initialLibraryLoadState == .validatingCachedContent(count: 0))
        guard case .loading = model.gridState else {
            Issue.record("An unvalidated empty cache must show loading, never the empty screen")
            await repository.releaseRemote()
            await load.value
            return
        }
        model.markInitialContentReady()
        #expect(
            model.initialLibraryLoadState == .validatingCachedContent(count: 0),
            "an empty cache has no viewport that can prove the remote library is empty")

        await repository.releaseRemote()
        await load.value
        #expect(model.allItems.map(\.uid) == [remote.uid])
        #expect(model.initialLibraryLoadState == .loadingContent(count: 1, usingCachedInventory: false))

        model.markInitialContentReady()
        #expect(model.initialLibraryLoadState == .contentReady(count: 1))
    }

    @Test func firstPagePendingCannotShowAnEmptyLibrary() async {
        let remote = photo("first-page", month: 1)
        let repository = ControlledStartupRepository(cached: nil, remote: [section([remote])])
        let model = TimelineViewModel(repository: repository, feed: makeVisibleContentFeed().feedCore)
        let load = Task { await model.load() }
        await repository.waitUntilRemoteRequested()
        #expect(model.initialLibraryLoadState == .preparingInventory)
        #expect(model.initialLibraryLoadState.knownCount == nil)
        if case .loading = model.gridState {} else { Issue.record("The first page has not arrived") }
        await repository.releaseRemote()
        await load.value
        #expect(!model.initialLibraryLoadState.isEmpty)
        #expect(model.allItems.map(\.uid) == [remote.uid])
    }

    @Test func successfulEmptyAccountCanFillLaterWithoutStayingEmpty() async {
        let remote = photo("later-upload", month: 1)
        let model = TimelineViewModel(
            repository: VisibleContentRepository(timelines: [[], [section([remote])]]),
            feed: makeVisibleContentFeed().feedCore
        )
        await model.load()
        #expect(model.initialLibraryLoadState.isCompletelyEmpty)
        if case .empty = model.gridState {} else { Issue.record("A successful empty listing must settle") }
        _ = await model.refreshLibrary()
        #expect(model.allItems.map(\.uid) == [remote.uid])
        if case .loaded = model.gridState {} else { Issue.record("Known photos must replace the empty screen") }
    }

    @Test(arguments: [false, true])
    func failedFirstReadNeverShowsEmptyEvenWithAnEmptyCache(hasCache: Bool) async {
        let model = TimelineViewModel(
            repository: FailedEmptyStartupRepository(hasCache: hasCache), feed: makeVisibleContentFeed().feedCore
        )
        await model.load()
        #expect(model.initialLibraryLoadState.failure != nil)
        #expect(!model.initialLibraryLoadState.isCompletelyEmpty)
        if case .failed = model.gridState {} else { Issue.record("A failed first listing must show failure") }
    }

    @Test func backendCancellationOfAnActiveFirstReadShowsFailure() async {
        for hasCache in [false, true] {
            let model = TimelineViewModel(
                repository: FailedEmptyStartupRepository(hasCache: hasCache, cancelled: true),
                feed: makeVisibleContentFeed().feedCore
            )
            await model.load()
            #expect(model.initialLibraryLoadState.failure != nil)
            #expect(!model.initialLibraryLoadState.isCompletelyEmpty)
            if case .failed = model.gridState {
            } else {
                Issue.record("An active cancelled first listing must show failure")
            }
        }
    }

    @Test func changedValidationTokenPerformsExactlyOneAuthoritativeLoad() async {
        let cached = photo("cached-stale", month: 1)
        let remote = photo("remote-current", month: 2)
        let repository = ValidatedStartupRepository(
            cached: [section([cached])],
            remote: [section([remote])],
            persistedToken: "event-7",
            currentToken: "event-8"
        )
        let model = TimelineViewModel(repository: repository, feed: makeVisibleContentFeed().feedCore)

        await model.load()

        #expect(model.allItems.map(\.uid) == [remote.uid])
        #expect(model.initialLibraryChangeToken == "event-8")
        #expect(await repository.remoteRequestCount == 1)
    }

    @Test func pendingPhotosShowOnlyInTheWholeLibraryGrid() async {
        let remote = photo("remote", month: 1)
        let model = TimelineViewModel(
            repository: MetadataStartupRepository(cached: [], remote: [section([remote])]),
            feed: makeVisibleContentFeed().feedCore)
        await model.load()
        let canonicalRevision = model.gridSourceRevision
        #expect(canonicalRevision % 4 == 0)

        let local = PhotoItem(
            uid: PhotoUID(localPending: .photoLibrary, identifier: "asset"), captureTime: Self.date(2026, 2, 1),
            mediaType: "image/jpeg")
        model.setPendingPresentation(
            PendingTimelinePresentation(
                revision: 1, membershipRevision: 1, snapshot: TimelineSnapshot(sections: [section([remote, local])]),
                localUIDs: [local.uid], favoriteIntents: [:],
                uploadBadges: PendingUploadBadges(base: [local.uid: .waiting]),
                isCanonical: false))

        #expect(model.gridItems.map(\.uid) == [remote.uid, local.uid])
        #expect(model.allItems.map(\.uid) == [remote.uid], "remote-only consumers keep the Proton timeline")
        #expect(model.gridSourceRevision == 6)
        #expect(model.pendingUploadBadges[local.uid] == .waiting)

        await model.select(.trash)
        #expect(!model.showsPendingPhotos)
        #expect(model.gridSourceRevision % 4 == 1)
        #expect(model.pendingUploadBadges.isEmpty)
    }

    @Test func aLibraryWithoutProtonPhotosStillShowsPendingPhotos() async {
        let model = TimelineViewModel(
            repository: MetadataStartupRepository(cached: [], remote: []), feed: makeVisibleContentFeed().feedCore)
        await model.load()
        guard case .empty = model.state else {
            Issue.record("expected an empty Proton library")
            return
        }
        let local = PhotoItem(
            uid: PhotoUID(localPending: .photoLibrary, identifier: "asset"), captureTime: Self.date(2026, 2, 1),
            mediaType: "image/jpeg")
        model.setPendingPresentation(
            PendingTimelinePresentation(
                revision: 1, membershipRevision: 1, snapshot: TimelineSnapshot(sections: [section([local])]),
                localUIDs: [local.uid], favoriteIntents: [:], uploadBadges: .empty, isCanonical: false))

        guard case .loaded(let sections) = model.gridState else {
            Issue.record("pending photos must show")
            return
        }
        #expect(sections.flatMap(\.items).map(\.uid) == [local.uid])
    }

    private func photo(_ id: String, month: Int) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: id),
            captureTime: Self.date(2026, month, 1),
            mediaType: "image/jpeg"
        )
    }

    private func section(_ items: [PhotoItem]) -> TimelineSection {
        TimelineSection(id: "visible-content", date: items.first?.captureTime ?? .distantPast, title: "", items: items)
    }

    private static func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }
}

@MainActor private func makeVisibleContentFeed() -> ThumbnailFeed {
    let namespace = "tests-visible-content-\(UUID().uuidString)"
    let root = timelineFeatureTestCacheRoot("visible")
    return ThumbnailFeed(
        cache: ThumbnailCache(namespace: namespace, rootDirectory: root), loader: VisibleContentThumbnailLoader())
}

private struct DelayedNames: PhotoNameSearchProvider, PhotoMetadataProvider {
    let index: AsyncStream<PhotoNameIndex>
    func photoNameIndex() async -> PhotoNameIndex { await index.first { _ in true } ?? .empty }
    func endPhotoNameSearch() async {}
    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata { throw CancellationError() }
}

private final class VisibleContentRepository: PhotosRepository, @unchecked Sendable {
    private let lock = NSLock()
    private var timelines: [[TimelineSection]]
    private let cachedDelay: Duration?

    init(timelines: [[TimelineSection]], cachedDelay: Duration? = nil) {
        self.timelines = timelines
        self.cachedDelay = cachedDelay
    }

    func loadTimeline() async throws -> [TimelineSection] {
        return lock.withLock {
            if timelines.count > 1 {
                return timelines.removeFirst()
            }
            return timelines.first ?? []
        }
    }

    func cachedTimeline() async -> [TimelineSection]? {
        if let cachedDelay {
            try? await Task.sleep(for: cachedDelay)
        }
        return nil
    }
}

private actor ControlledStartupRepository: PhotosRepository {
    private let cached: [TimelineSection]?
    private let remote: [TimelineSection]
    private let provisional: [TimelineSection]?
    private var provisionalObserver: (@Sendable (ProvisionalTimelineSnapshot) async -> Void)?
    private var remoteRequested = false
    private(set) var remoteRequestCount = 0
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    init(cached: [TimelineSection]?, remote: [TimelineSection], provisional: [TimelineSection]? = nil) {
        self.cached = cached
        self.remote = remote
        self.provisional = provisional
    }

    func loadTimelineSnapshot(
        onProvisional: @escaping @Sendable (ProvisionalTimelineSnapshot) async -> Void
    ) async throws -> TimelineLoadSnapshot {
        provisionalObserver = onProvisional
        defer { provisionalObserver = nil }
        if let provisional { await onProvisional(ProvisionalTimelineSnapshot(sections: provisional)) }
        return TimelineLoadSnapshot(sections: try await loadTimeline(), validationToken: nil)
    }

    func cachedTimeline() async -> [TimelineSection]? { cached }

    func loadTimeline() async throws -> [TimelineSection] {
        remoteRequested = true
        remoteRequestCount += 1
        requestWaiters.forEach { $0.resume() }
        requestWaiters.removeAll(keepingCapacity: false)
        await withCheckedContinuation { releaseContinuation = $0 }
        return remote
    }

    func waitUntilRemoteRequested() async {
        guard !remoteRequested else { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }

    func releaseRemote() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private struct MetadataStartupRepository: PhotosRepository {
    let cached: [TimelineSection]
    let remote: [TimelineSection]

    func cachedTimeline() async -> [TimelineSection]? { cached }
    func loadTimeline() async throws -> [TimelineSection] { remote }
}

private actor ValidatedStartupRepository: PhotosRepository, LibraryChangeTokenProvider {
    let cached: [TimelineSection]
    let remote: [TimelineSection]
    private var persistedToken: String
    private let currentToken: String
    private(set) var remoteRequestCount = 0

    init(
        cached: [TimelineSection],
        remote: [TimelineSection],
        persistedToken: String,
        currentToken: String
    ) {
        self.cached = cached
        self.remote = remote
        self.persistedToken = persistedToken
        self.currentToken = currentToken
    }

    func cachedTimelineSnapshot() async -> CachedTimelineSnapshot? {
        CachedTimelineSnapshot(sections: cached, validationToken: persistedToken)
    }

    func loadTimeline() async throws -> [TimelineSection] { try await loadTimelineSnapshot().sections }

    func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
        remoteRequestCount += 1
        persistedToken = currentToken
        return TimelineLoadSnapshot(sections: remote, validationToken: currentToken)
    }

    func libraryChangeToken() async throws -> String { currentToken }
}

private actor VisibleContentLibrary: PhotoLibraryProvider {
    private var timelines: [PhotoFilter: [[TimelineSection]]]
    private let delayAfterFirstRequest: [PhotoFilter: Duration]
    private var requestCounts: [PhotoFilter: Int] = [:]

    init(
        timelines: [PhotoFilter: [[TimelineSection]]],
        delayAfterFirstRequest: [PhotoFilter: Duration] = [:]
    ) {
        self.timelines = timelines
        self.delayAfterFirstRequest = delayAfterFirstRequest
    }

    func timeline(filter: PhotoFilter) async throws -> [TimelineSection] {
        let count = requestCounts[filter, default: 0]
        requestCounts[filter] = count + 1
        if count > 0, let delay = delayAfterFirstRequest[filter] {
            try? await Task.sleep(for: delay)
        }
        var sequence = timelines[filter] ?? []
        if sequence.count > 1 {
            let next = sequence.removeFirst()
            timelines[filter] = sequence
            return next
        }
        return sequence.first ?? []
    }
}

private actor VisibleContentThumbnailLoader: ThumbnailBatchLoader {
    func loadThumbnails(
        for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult { .delivered }
}

private struct FailedEmptyStartupRepository: PhotosRepository {
    enum Failure: Error { case firstRead }
    let hasCache: Bool
    var cancelled = false
    func cachedTimeline() async -> [TimelineSection]? { hasCache ? [] : nil }
    func loadTimeline() async throws -> [TimelineSection] {
        if cancelled { throw CancellationError() }
        throw Failure.firstRead
    }
}

private actor RetryingProvisionalRepository: PhotosRepository {
    let first: [TimelineSection]
    let second: [TimelineSection]
    private(set) var readCount = 0
    private var released: Set<Int> = []
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]

    init(first: [TimelineSection], second: [TimelineSection]) {
        self.first = first
        self.second = second
    }

    func loadTimeline() async throws -> [TimelineSection] { try await loadTimelineSnapshot().sections }
    func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
        try await loadTimelineSnapshot(onProvisional: { _ in })
    }

    func loadTimelineSnapshot(
        onProvisional: @escaping @Sendable (ProvisionalTimelineSnapshot) async -> Void
    ) async throws -> TimelineLoadSnapshot {
        readCount += 1
        let read = readCount
        let sections = read == 1 ? first : second
        await onProvisional(ProvisionalTimelineSnapshot(sections: sections))
        if !released.contains(read) { await withCheckedContinuation { waiters[read] = $0 } }
        try Task.checkCancellation()
        if read == 1 { throw URLError(.networkConnectionLost) }
        return TimelineLoadSnapshot(sections: sections, validationToken: "retry-complete")
    }

    func release(read: Int) {
        released.insert(read)
        waiters.removeValue(forKey: read)?.resume()
    }
}
