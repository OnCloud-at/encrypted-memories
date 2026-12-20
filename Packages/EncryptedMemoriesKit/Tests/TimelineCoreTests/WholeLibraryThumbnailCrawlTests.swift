import CryptoKit
import Foundation
import MediaByteCache
import PhotosCore
import Testing

@testable import MediaFeedCore
@testable import TimelineCore

#if DEBUG
    func crawlItem(_ id: String) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "crawl", nodeID: id), captureTime: Date(timeIntervalSince1970: 1_700_000_000),
            mediaType: "image/jpeg")
    }

    /// `workerStarts` counts every start of the feed workers, also for the update coordinator. A restart of the
    /// whole-library crawl shows in `diskProbes`: it checks every photo of the library on disk again.
    struct CrawlCounts: CustomStringConvertible, Sendable {
        var workerStarts = 0
        var diskProbes = 0
        var requests = 0
        var decodes = 0

        static func - (lhs: CrawlCounts, rhs: CrawlCounts) -> CrawlCounts {
            CrawlCounts(
                workerStarts: lhs.workerStarts - rhs.workerStarts, diskProbes: lhs.diskProbes - rhs.diskProbes,
                requests: lhs.requests - rhs.requests, decodes: lhs.decodes - rhs.decodes)
        }

        var description: String {
            "workerStarts=\(workerStarts) diskProbes=\(diskProbes) requests=\(requests) decodes=\(decodes)"
        }
    }

    private struct CrawlProgress: Equatable {
        let probes: Int
        let requests: Int
        let missing: Set<PhotoUID>
        let feedIsBusy: Bool
        let pendingUpdates: Int
    }

    private struct CrawlStall {
        enum Status { case ready, waiting, stalled }

        let limit: Int
        private(set) var previous: CrawlProgress?
        private(set) var unchanged = 0

        mutating func record(_ sample: CrawlProgress) -> Status {
            unchanged = previous == sample ? unchanged + 1 : 0
            previous = sample
            if !sample.feedIsBusy, sample.pendingUpdates == 0 {
                return sample.missing.isEmpty ? .ready : .stalled
            }
            return unchanged >= limit ? .stalled : .waiting
        }
    }

    @Test func crawlStallCountsOnlyUnchangedProgress() {
        func sample(_ missing: Set<PhotoUID>, busy: Bool = true, pending: Int = 0) -> CrawlProgress {
            CrawlProgress(probes: 3, requests: 2, missing: missing, feedIsBusy: busy, pendingUpdates: pending)
        }
        var stall = CrawlStall(limit: 2)
        #expect(stall.record(sample([], busy: false)) == .ready)
        let first = crawlItem("evicted").uid
        let second = crawlItem("rewritten").uid
        #expect(stall.record(sample([second])) == .waiting)
        #expect(stall.record(sample([second])) == .waiting)
        #expect(stall.record(sample([first])) == .waiting)
        #expect(stall.unchanged == 0)
        #expect(stall.record(sample([first])) == .waiting)
        #expect(stall.record(sample([first], pending: 1)) == .waiting)
        #expect(stall.unchanged == 0)
        #expect(stall.record(sample([first], pending: 1)) == .waiting)
        #expect(stall.record(sample([first], busy: false, pending: 1)) == .waiting)
        #expect(stall.unchanged == 0)
        #expect(stall.record(sample([first], busy: false, pending: 1)) == .waiting)
        #expect(stall.record(sample([first], busy: false, pending: 1)) == .stalled)
        #expect(stall.record(sample([], busy: false)) == .ready)
    }

    /// One shared timeline model with a real feed and an encrypted cache. `refresh()` does what the Mac host does
    /// after a refresh: it hands the added photos to the incremental update coordinator. With sources, every changed
    /// whole library also reaches the feed as a source scope, as the source analysis runtime of the app delivers it.
    @MainActor struct CrawlFixture {
        let directory: URL
        let library: CrawlLibrary
        let loader: CountingThumbnails
        let cache: ThumbnailCache
        let feed: ThumbnailFeedCore
        let timeline: TimelineViewModel
        let diagnostics: PhotoDiagnostics
        let probes: ProbeCounter
        let refused: Set<PhotoUID>
        let sources: CrawlSources?
        let updates = LibraryThumbnailUpdateCoordinator(policy: .init(pollInterval: .milliseconds(10)))
        private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        static func loaded(
            photoCount: Int, extra: [PhotoItem] = [], trash: [PhotoItem] = [], refusing: Set<PhotoUID> = [],
            holding: PhotoUID? = nil, withSources: Bool = false,
            configuration: ThumbnailFeedCoreConfiguration = ThumbnailFeedCoreConfiguration()
        ) async throws -> CrawlFixture {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "whole-library-crawl-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let items = (0..<photoCount).map { crawlItem("photo-\($0)") } + extra
            let library = CrawlLibrary(items: items, trash: trash)
            let loader = CountingThumbnails(refusing: refusing, holding: holding)
            let cache = ThumbnailCache(rootDirectory: directory)
            cache.configure(accountUID: "crawl", key: SymmetricKey(size: .bits256))
            let diagnostics = PhotoDiagnostics()
            let feed = ThumbnailFeedCore(
                cache: cache, loader: loader, configuration: configuration, diagnostics: diagnostics)
            let probes = ProbeCounter()
            feed.setDiskProbeHookForTesting { probes.increment() }
            let timeline = TimelineViewModel(repository: library, feed: feed, library: library)
            let sources = withSources ? CrawlSources() : nil
            if let sources {
                let bound = await feed.bindDerivedDataEpoch(sources.graph.runtimeEpoch)
                #expect(bound)
            }
            let fixture = CrawlFixture(
                directory: directory, library: library, loader: loader, cache: cache, feed: feed,
                timeline: timeline, diagnostics: diagnostics, probes: probes, refused: refusing, sources: sources)
            await timeline.load()
            await fixture.publishSources()
            // A held photo blocks its crawl batch, so that test goes on while the first crawl still runs.
            if holding == nil {
                try await fixture.waitUntilIdle(expecting: items.map(\.uid).filter { !refusing.contains($0) })
            }
            return fixture
        }

        func refresh() async {
            let result = await timeline.refreshLibrary()
            await publishSources()
            updates.reconcile(
                currentUIDs: timeline.wholeLibraryUIDs, addedUIDs: result.addedUIDs,
                onStateChange: { [continuation = changes.continuation] _ in continuation.yield() },
                resolver: { [feed] uids, enqueueMissing in
                    await feed.libraryUpdateResolution(for: uids, enqueueMissing: enqueueMissing)
                })
            try? await waitUntilIdle(expecting: expectedOnDisk)
        }

        /// Commits a changed whole library as the authoritative inventory of the one source and hands the scope change
        /// to the feed. An unchanged library commits nothing, as the source coordinator of the app does.
        func publishSources() async {
            guard let sources else { return }
            let items = timeline.wholeLibraryItemsForViewer
            guard items != sources.published, let lease = sources.graph.beginRefresh(sources.source.id),
                let change = sources.graph.commit(
                    items.map(LibrarySourceItem.complete), validationToken: nil, using: lease)
            else { return }
            sources.published = items
            _ = await feed.reconcile(
                selected: change.selectedScope, analysis: change.analysisScope,
                retention: change.thumbnailRetentionScope)
        }

        /// Every photo of the whole library whose thumbnail Proton does not refuse.
        var expectedOnDisk: [PhotoUID] { timeline.wholeLibraryUIDs.filter { !refused.contains($0) } }

        /// Join the delayed timeline start and sample after feed or update progress. A drained queue can still
        /// have workers writing their last batch. Recheck every expected UID so eviction wakes the stall counter too.
        func waitUntilIdle(
            expecting expected: [PhotoUID] = [], sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let continuation = changes.continuation
            feed.setWorkerBatchCompletionHookForTesting { continuation.yield() }
            defer { feed.setWorkerBatchCompletionHookForTesting(nil) }
            await timeline.waitForWholeLibraryCrawlStart()
            var stall = CrawlStall(limit: 400)
            var notifications = changes.stream.makeAsyncIterator()
            while true {
                let feedIsBusy = await feed.hasRunningCrawlForTesting()
                let missing = Set(expected.filter { !cache.hasUsableDiskData($0) })
                let sample = CrawlProgress(
                    probes: probes.value, requests: await loader.totalRequests, missing: missing,
                    feedIsBusy: feedIsBusy,
                    pendingUpdates: updates.state.pendingCount)
                switch stall.record(sample) {
                case .ready:
                    return
                case .waiting:
                    if await notifications.next() == nil { throw CancellationError() }
                case .stalled:
                    try #require(
                        Bool(false),
                        Comment(rawValue: "The crawl stalled with \(missing.count) missing thumbnails: \(sample)."),
                        sourceLocation: sourceLocation)
                }
            }
        }

        func counts() async -> CrawlCounts {
            CrawlCounts(
                workerStarts: await feed.workerStartCountForTesting(), diskProbes: probes.value,
                requests: await loader.totalRequests,
                decodes: diagnostics.counter("thumb.ramDecodeStarted"))
        }

        func close() async {
            changes.continuation.finish()
            await feed.stopPrefetchAndWait()
            updates.cancel()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// The one library source of the fixture and the inventory it last committed.
    @MainActor final class CrawlSources {
        let graph = LibrarySourceGraph()
        let source = LibrarySource(id: SourceID("crawl-library"), capabilities: .readThumbnail)
        var published: [PhotoItem]?

        init() {
            _ = graph.commitSourceSet([source], using: graph.beginSourceSetRefresh())
        }
    }

    final class ProbeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    /// The whole library and Recently Deleted of one account, with no saved timeline.
    actor CrawlLibrary: PhotosRepository, PhotoLibraryProvider {
        private var items: [PhotoItem]
        private var trash: [PhotoItem]

        init(items: [PhotoItem], trash: [PhotoItem]) {
            self.items = items
            self.trash = trash
        }

        func add(_ item: PhotoItem) { items.append(item) }

        func remove(_ uid: PhotoUID) { items.removeAll { $0.uid == uid } }

        func restore(_ item: PhotoItem) {
            trash.removeAll { $0.uid == item.uid }
            items.append(item)
        }

        func loadTimeline() async throws -> [TimelineSection] { Self.sections(items) }

        func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
            TimelineLoadSnapshot(sections: Self.sections(items), validationToken: "token-\(items.count)")
        }

        func timeline(filter: PhotoFilter) async throws -> [TimelineSection] {
            filter == .trash ? Self.sections(trash) : []
        }

        private static func sections(_ items: [PhotoItem]) -> [TimelineSection] {
            items.isEmpty ? [] : [TimelineSection(id: "crawl", date: items[0].captureTime, title: "", items: items)]
        }
    }

    /// Counts every thumbnail request per photo when it arrives. Refused photos get an item error; a held photo waits
    /// for release.
    actor CountingThumbnails: ThumbnailBatchLoader {
        private let refusing: Set<PhotoUID>
        private var holding: PhotoUID?
        private var held: [CheckedContinuation<Void, Never>] = []
        private var perPhoto: [PhotoUID: Int] = [:]
        private(set) var totalRequests = 0

        init(refusing: Set<PhotoUID>, holding: PhotoUID?) {
            self.refusing = refusing
            self.holding = holding
        }

        func requests(for uid: PhotoUID) -> Int { perPhoto[uid, default: 0] }

        func hold(_ uid: PhotoUID) { holding = uid }

        func releaseHeld() {
            holding = nil
            held.forEach { $0.resume() }
            held.removeAll()
        }

        func loadThumbnails(
            for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
        ) async -> ThumbnailBatchLoadResult {
            var errors: [PhotoUID: String] = [:]
            for uid in uids {
                perPhoto[uid, default: 0] += 1
                totalRequests += 1
                if uid == holding { await withCheckedContinuation { held.append($0) } }
                if refusing.contains(uid) {
                    errors[uid] = "no thumbnail"
                } else {
                    onLoaded(uid, Data("thumbnail-\(uid.nodeID)".utf8))
                }
            }
            return ThumbnailBatchLoadResult(itemErrors: errors)
        }
    }
#endif
