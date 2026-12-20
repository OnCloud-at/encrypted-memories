import Foundation
import MediaByteCache
import MediaFeedCore
import PhotosCore
import SQLiteTestSupport
import Testing

@testable import TimelineCore

@Suite struct ProvisionalTimelinePresentationTests {
    @Test func aFinishedProducerEndsTheWaitForAnUndeliveredPage() async {
        let page = AsyncTestSignal()
        let finished = AsyncTestSignal()
        finished.fire()
        #expect(await page.wait(until: finished) == false)
    }

    #if DEBUG
        @MainActor @Test func cancellationRemovesProvisionalRowsWithoutCertifyingEmpty() async throws {
            try await withHeldPresentation { model, repository in
                model.markInitialContentReady()
                #expect(model.gridItems.count == 10)
                model.cancelLoadAndCrawlStart()
                await repository.release()
            } after: { model in
                #expect(model.gridItems.isEmpty)
                #expect(model.gridSections.isEmpty)
                #expect(model.allItems.isEmpty)
                #expect(model.wholeLibraryUIDs.isEmpty)
                #expect(model.wholeLibraryInventoryAuthority == .hydrating)
                #expect(model.initialLibraryChangeToken == "")
                #expect(model.initialLibraryLoadState == .preparingInventory)
                #expect(!model.initialLibraryLoadState.isCompletelyEmpty)
            }
        }
    #endif

    #if DEBUG
        @MainActor @Test func anEmptyPageDoesNotCertifyEmptyUntilCompletion() async throws {
            try await withHeldPresentation(count: 0) { model, repository in
                #expect(model.gridItems.isEmpty)
                #expect(model.provisionalRevision == 0)
                let gridBefore = model.gridItems.map(\.uid)
                await repository.deliver(ProvisionalTimelineSnapshot(sections: []))
                #expect(model.provisionalRevision == 0, "An empty first projection does not advance the revision")
                #expect(model.gridItems.map(\.uid) == gridBefore, "An empty first projection leaves the grid unchanged")
                #expect(model.initialLibraryLoadState.knownCount == nil)
                model.markInitialContentReady()
                #expect(!model.initialLibraryLoadState.isContentReady)
                #expect(!model.initialLibraryLoadState.isCompletelyEmpty)
                #expect(model.wholeLibraryInventoryAuthority == .hydrating)
                #expect(model.initialLibraryChangeToken == nil)
                await repository.release()
            } after: { model in
                #expect(model.initialLibraryLoadState.isCompletelyEmpty)
                #expect(model.wholeLibraryInventoryAuthority == .authoritative)
                #expect(model.initialLibraryChangeToken == "completed")
            }
        }
    #endif

    #if DEBUG
        @MainActor @Test func leavingAllPhotosEndsPreviewDemandWhileTheLibraryLoads() async throws {
            try await withHeldPresentation { model, repository in
                let demand = try #require(await repository.demand)
                #expect(demand.isActive)
                await model.select(.trash)
                #expect(!demand.isActive)
                await repository.release()
            } after: { model in
                #expect(model.wholeLibraryUIDs.count == 10)
                #expect(model.wholeLibraryInventoryAuthority == .authoritative)
                #expect(model.filter == .trash)
            }
        }

        @MainActor private func withHeldPresentation(
            count: Int = 10,
            loader: any ThumbnailBatchLoader = NoThumbnails(),
            during: @MainActor (TimelineViewModel, HeldProvisionalRepository) async throws -> Void,
            after: @MainActor (TimelineViewModel) -> Void
        ) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let repository = HeldProvisionalRepository(count: count)
            let feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: loader)
            let model = TimelineViewModel(repository: repository, feed: feed)
            let finished = AsyncTestSignal()
            let loading = Task {
                defer { finished.fire() }
                await model.load()
            }
            do {
                try #require(await repository.waitUntilPageWasDelivered(until: finished))
                try await during(model, repository)
                await loading.value
                after(model)
            } catch {
                model.cancelLoadAndCrawlStart()
                await repository.release()
                await loading.value
                await feed.stopPrefetch()
                throw error
            }
            await feed.stopPrefetch()
        }
    #endif

    #if DEBUG
        @MainActor @Test func anEmptyPageRetractsAShownProvisionalPreviewUntilTheLoadCompletes() async throws {
            let loader = AuthorizingThumbnailLoader()
            try await withHeldPresentation(loader: loader) { model, repository in
                let expected = Set((0..<10).map { PhotoUID(volumeID: "volume", nodeID: "photo-\($0)") })
                #expect(Set(model.gridItems.map(\.uid)) == expected, "The held page is shown provisionally")
                #expect(await loader.authorizedUIDs == expected)
                #expect(model.isProvisionalPresentation)
                model.markInitialContentReady()
                #expect(model.initialLibraryLoadState.isContentReady)
                await repository.deliver(ProvisionalTimelineSnapshot(sections: []))
                #expect(await loader.authorizedUIDs.isEmpty, "Retraction clears the provisional thumbnail access")
                #expect(model.gridItems.isEmpty, "The retracted page leaves no stale rows in the grid")
                #expect(!model.isProvisionalPresentation)
                #expect(model.initialLibraryLoadState.knownCount == nil, "Retraction clears the provisional count")
                #expect(!model.initialLibraryLoadState.isContentReady, "The retracted frame stays retracted")
                #expect(!model.initialLibraryLoadState.hasSettled, "The retraction does not settle the load")
                #expect(!model.initialLibraryLoadState.isCompletelyEmpty)
                await repository.release()
            } after: { model in
                let expected = Set((0..<10).map { PhotoUID(volumeID: "volume", nodeID: "photo-\($0)") })
                #expect(Set(model.gridItems.map(\.uid)) == expected, "The completed load restores the rows")
                #expect(!model.isProvisionalPresentation)
                #expect(model.wholeLibraryInventoryAuthority == .authoritative)
                #expect(model.initialLibraryChangeToken == "completed")
                #expect(!model.initialLibraryLoadState.hasSettled, "The final load needs a new presentable frame")
                model.markInitialContentReady()
                #expect(model.initialLibraryLoadState.hasSettled)
            }
        }
    #endif

    #if DEBUG
        @MainActor @Test func knownRowsAppearOnlyInPresentationUntilTheCompleteLoadQualifies() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let repository = HeldProvisionalRepository()
            let feed = ThumbnailFeedCore(
                cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
            let model = TimelineViewModel(repository: repository, feed: feed)
            let finished = AsyncTestSignal()
            let loading = Task {
                defer { finished.fire() }
                await model.load()
            }
            do {
                try #require(
                    await repository.waitUntilPageWasDelivered(until: finished),
                    "SETUP: the page producer must enter its hold")
                let expected = Set((0..<10).map { PhotoUID(volumeID: "volume", nodeID: "photo-\($0)") })
                #expect(Set(model.gridItems.map(\.uid)) == expected, "Only the grid receives provisional known rows")
                #expect(model.gridItems.count == 10, "Never invent an estimated total")
                #expect(model.initialLibraryLoadState.knownCount == 10)
                #expect(model.allItems.isEmpty, "An unfinished page is not the business inventory")
                #expect(model.wholeLibraryUIDs.isEmpty)
                #expect(model.wholeLibraryInventoryAuthority == .hydrating)
                #expect(model.initialLibraryChangeToken == nil)
                #expect(!model.initialLibraryLoadState.isCompletelyEmpty)
                model.markInitialContentReady()
                #expect(
                    model.initialLibraryLoadState.isContentReady, "An encoded known-photo placeholder frame can show")
                #expect(!model.initialLibraryLoadState.hasSettled, "Showing placeholders does not finish the listing")
                #expect(model.wholeLibraryInventoryAuthority == .hydrating)
                #expect(model.initialLibraryChangeToken == nil)
                await repository.release()
                await loading.value
                #expect(Set(model.allItems.map(\.uid)) == expected)
                #expect(Set(model.wholeLibraryUIDs) == expected)
                #expect(model.wholeLibraryInventoryAuthority == .authoritative)
                #expect(model.initialLibraryChangeToken == "completed")
                #expect(model.gridItems.count == 10)
                model.markInitialContentReady()
                #expect(model.initialLibraryLoadState.hasSettled)
            } catch {
                model.cancelLoadAndCrawlStart()
                await repository.release()
                await loading.value
                await feed.stopPrefetch()
                throw error
            }
            await feed.stopPrefetch()
        }
    #endif
}

private actor HeldProvisionalRepository: PhotosRepository {
    private enum Fault: Error { case laterPage }
    private let sections: [TimelineSection]
    private(set) var demand: ProvisionalTimelineDemand?
    private var onProvisional: (@Sendable (ProvisionalTimelineSnapshot) async -> Void)?
    private let pageDeliveredSignal = AsyncTestSignal()
    private var released = false
    private var failing = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(count: Int = 10) {
        let items = (0..<count).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "volume", nodeID: "photo-\($0)"),
                captureTime: Date(timeIntervalSince1970: Double($0 + 1)), mediaType: "image/jpeg")
        }
        sections = [TimelineSection(id: "all", date: items.first?.captureTime ?? .distantPast, title: "", items: items)]
    }

    func loadTimeline() async throws -> [TimelineSection] { try await loadTimelineSnapshot().sections }
    func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
        try await loadTimelineSnapshot(onProvisional: { _ in })
    }

    func loadTimelineSnapshot(
        demand: ProvisionalTimelineDemand,
        onProvisional: @escaping @Sendable (ProvisionalTimelineSnapshot) async -> Void
    ) async throws -> TimelineLoadSnapshot {
        self.demand = demand
        return try await loadTimelineSnapshot(onProvisional: onProvisional)
    }

    func loadTimelineSnapshot(
        onProvisional: @escaping @Sendable (ProvisionalTimelineSnapshot) async -> Void
    ) async throws -> TimelineLoadSnapshot {
        self.onProvisional = onProvisional
        await onProvisional(ProvisionalTimelineSnapshot(sections: sections))
        pageDeliveredSignal.fire()
        if !released { await withCheckedContinuation { continuation = $0 } }
        try Task.checkCancellation()
        if failing { throw Fault.laterPage }
        return TimelineLoadSnapshot(sections: sections, validationToken: "completed")
    }

    /// Delivers one more provisional page while the load is held; the call ends when the observer applied it.
    func deliver(_ page: ProvisionalTimelineSnapshot) async {
        await onProvisional?(page)
    }

    func waitUntilPageWasDelivered(until producerFinished: AsyncTestSignal) async -> Bool {
        await pageDeliveredSignal.wait(until: producerFinished)
    }

    func release(failing: Bool = false) {
        self.failing = failing
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor AuthorizingThumbnailLoader: ThumbnailBatchLoader, ProvisionalThumbnailAuthorizing {
    private(set) var authorizedUIDs: Set<PhotoUID> = []

    func beginProvisionalThumbnailAccess() async -> UUID? { UUID() }

    func updateProvisionalThumbnailAccess(_ uids: [PhotoUID], using lease: UUID) async {
        authorizedUIDs = Set(uids)
    }

    func endProvisionalThumbnailAccess(_ lease: UUID) async {
        authorizedUIDs = []
    }

    func loadThumbnails(
        for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult {
        .delivered
    }
}
