import CryptoKit
import Foundation
import MediaLocationCore
import PhotosCore
import Testing
import TimelineCore

@testable import DesignSystemCore
@testable import MLSearchCore
@testable import MLSearchFeature

@MainActor @Suite struct SmartSearchDiscoverySchedulerTests {
    /// The production retry delays scaled from seconds to milliseconds, for a test that exhausts the save budget.
    private static let shortRetryDelays: [Duration] = [.milliseconds(1), .milliseconds(2), .milliseconds(4)]

    #if DEBUG
        @Test func crawlingSearchAndSupportShareBoundedClassifications() async throws {
            let index = PhotoLocationIndex()
            var time: TimeInterval = 0
            index.nowForTesting = { time }
            func points(_ range: Range<Int>) -> [PhotoCoordinate] {
                range.map {
                    PhotoCoordinate(
                        uid: PhotoUID(volumeID: "test", nodeID: "search-crawl-\($0)"),
                        latitude: 20, longitude: 30, date: Date(timeIntervalSince1970: 1_700_000_000))
                }
            }
            index.replaceAll(points(0..<1000))
            index.updateScanProgress(PhotoLocationScanProgress(phase: .scanning))
            let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
                _, _ in
                "Test place"
            }
            defer { scheduler.reset() }
            let items = points(0..<2050).map { PhotoItem(uid: $0.uid, captureTime: $0.date, mediaType: "image/jpeg") }
            let sections = [TimelineSection(id: "all", date: items[0].captureTime, title: "", items: items)]
            var analyzed: [ObjectIdentifier: PhotoPlaceEvidence] = [:]
            func curate() async {
                _ = index.placeEvidence()
                await index.waitForPlaceEvidenceForTesting()
                let evidence = index.placeEvidence()
                analyzed[ObjectIdentifier(evidence)] = evidence
                scheduler.update(
                    sections: sections, timelineRevision: 1, favoriteUIDs: [], coordinates: index.coordinates,
                    smartSearch: nil, placeRevision: index.placeRevision, locationEvidence: evidence)
                await scheduler.waitForRefreshForTesting()
            }
            await curate()
            for batch in 1...20 {
                time = Double(batch)
                index.merge(points((1000 + (batch - 1) * 50)..<(1000 + batch * 50)))
                await curate()
                let count = scheduler.discovery.forYou.filter { $0.kind == .place }.reduce(0) {
                    $0 + ($1.matchCount ?? 0)
                }
                #expect(count == (batch < 10 ? 1000 : batch < 20 ? 1500 : 2000))
            }
            #expect(analyzed.values.reduce(0) { $0 + $1.analysisStartsForTesting } == 3)
            time = 40
            index.merge(points(2000..<2050))
            await curate()
            let support = await index.photoPlaceSupportSnapshot()
            #expect(support.first?.photoCount == 2000, "Support must share the last classified snapshot during a crawl")
            #expect(analyzed.values.reduce(0) { $0 + $1.analysisStartsForTesting } == 3)
            index.updateScanProgress(PhotoLocationScanProgress(phase: .completed))
            await curate()
            #expect(analyzed.values.reduce(0) { $0 + $1.analysisStartsForTesting } == 4)
            #expect((await index.photoPlaceSupportSnapshot()).first?.photoCount == 2050)
        }
    #endif

    @Test func missingModelStillYieldsToActiveNativeIndexing() async throws {
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            nil
        }
        defer { scheduler.reset() }
        let item = PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "a"), captureTime: Date(), mediaType: "image/jpeg")
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: [item])],
            timelineRevision: 1, favoriteUIDs: [item.uid], coordinates: [],
            snapshot: MLSmartSearchSnapshot(
                isEnabled: true, selectedModelID: MLModelID("visual-model"),
                phase: .notInstalled(downloadable: false), installedModelBytes: 0, availableModels: [],
                isSearchAvailable: false,
                indexingState: .indexing(
                    MLSmartSearchAggregateProgress(
                        totalWorkUnits: 100, settledWorkUnits: 1, permanentlyUnavailableAssets: 0))),
            indexedAssetCount: { 0 }, searchEvidence: nil)
        try await Task.sleep(for: .milliseconds(25))
        #expect(!scheduler.discovery.hasComputed)
    }

    @Test func unknownContentCannotGenerateWithoutACacheProvider() async throws {
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            nil
        }
        defer { scheduler.reset() }
        let item = PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "a"), captureTime: Date(), mediaType: "image/jpeg")
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: [item])],
            timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
            indexedAssetCount: { 0 }, searchEvidence: nil, cacheContentIsSettled: false)
        try await Task.sleep(for: .milliseconds(25))
        #expect(!scheduler.discovery.hasComputed, "unknown favorites are not an authoritative empty set")
    }

    @Test func unknownContentCancelsAnInFlightEvidenceScan() async throws {
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            nil
        }
        defer { scheduler.reset() }
        let probe = CancellationProbe()
        func apply(settled: Bool) {
            scheduler.update(
                sections: [], timelineRevision: 1, favoriteUIDs: [], coordinates: [],
                snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
                searchEvidence: { try await probe.wait() }, cacheContentIsSettled: settled)
        }
        apply(settled: true)
        for _ in 0..<200 where !(await probe.started) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await probe.started)
        apply(settled: false)
        for _ in 0..<200 where !(await probe.cancelled) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await probe.cancelled, "losing content authority must stop work before publication or persistence")
    }

    @Test(arguments: [false, true]) func unknownFavoritesPreserveTheSavedCollectionUntilRecovery(
        knownEmpty: Bool
    ) async throws {
        let cache = SnapshotCache()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let favorites: Set<PhotoUID> = knownEmpty ? [] : Set(items.map(\.uid))
        func apply(_ scheduler: SmartSearchDiscoveryScheduler, known: Bool) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                timelineRevision: 1, favoriteUIDs: known ? favorites : [], coordinates: [], snapshot: .disabled,
                indexedAssetCount: { 0 }, searchEvidence: nil, cacheContentIsSettled: known,
                cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        apply(first, known: true)
        for _ in 0..<200 where await cache.saves == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let original = try #require(await cache.data)
        let expected = first.discovery.forYou
        first.reset()
        let second = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        defer { second.reset() }
        apply(second, known: false)
        try await Task.sleep(for: .milliseconds(25))
        #expect(!second.discovery.hasComputed)
        #expect(await cache.data == original)
        #expect(await cache.saves == 1)
        apply(second, known: true)
        for _ in 0..<200 where !second.discovery.hasComputed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(second.discovery.hasComputed, "a successful empty favorite response is still authoritative")
        #expect(second.discovery.forYou == expected)
        #expect(await cache.data == original)
        #expect(await cache.saves == 1, "recovery must restore, not replace, the saved collection")
    }

    @Test(arguments: [false, true]) func invalidRowsDisappearEvenWhenRefreshIsBlocked(policyChange: Bool) async throws {
        let probe = EvidenceProbe()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let runtime = LibraryRuntimeState()
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { scheduler.reset() }
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
            timelineRevision: 1, favoriteUIDs: Set(items.map(\.uid)), coordinates: [],
            snapshot: policyChange ? .disabled : visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
            searchEvidence: { await probe.query(sensitive: items[0].uid, conceptUIDs: items.map(\.uid)) })
        for _ in 0..<200 where !scheduler.discovery.lastRefreshCompleted { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!scheduler.discovery.forYou.isEmpty)
        runtime.update { $0.activeSearchCount = 1 }
        let remaining = policyChange ? items : []
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: remaining)],
            timelineRevision: policyChange ? 1 : 2, favoriteUIDs: Set(remaining.map(\.uid)), coordinates: [],
            snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 }, searchEvidence: nil,
            libraryIsSettled: false)
        #expect(
            scheduler.discovery.forYou.isEmpty,
            "deletions and a newly enabled sensitive policy invalidate old rows before background work")
        #expect(scheduler.discovery.chips.isEmpty)
    }

    /// Invalidated rows are hidden at once, but only the replacement refresh proves that a selected suggestion is
    /// gone. Until then both hosts must keep it; `.drop` cleared the iOS query and re-ran the macOS title as text.
    @Test(arguments: ["favorites", "deletion"]) func invalidatedSelectionWaitsForItsReplacement(
        change: String
    ) async throws {
        let start = Date(timeIntervalSince1970: 1_718_413_200)
        let items = (0..<20).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "item-\($0)"),
                captureTime: start.addingTimeInterval(Double($0) * 600), mediaType: "image/jpeg")
        }
        let favorites = Set(items.prefix(8).map(\.uid))
        let runtime = LibraryRuntimeState()
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { scheduler.reset() }
        scheduler.update(
            sections: [TimelineSection(id: "all", date: start, title: "", items: items)], timelineRevision: 1,
            favoriteUIDs: favorites, coordinates: [], smartSearch: nil)
        for _ in 0..<200 where scheduler.discovery.settledContent == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let before = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: favorites)
        let selected = try #require(
            scheduler.discovery.displayableSuggestions(content: before, snapshot: nil).first {
                $0.kind == .favorites && $0.matchingUIDs == favorites
            })

        // The user keeps the selected results open, so the replacement refresh waits.
        let search = runtime.beginActivity(.search)
        let removed = items[0].uid
        let remaining = change == "deletion" ? Array(items.dropFirst()) : items
        let revision: UInt64 = change == "deletion" ? 2 : 1
        let changedFavorites = favorites.subtracting([removed])
        scheduler.update(
            sections: [TimelineSection(id: "all", date: start, title: "", items: remaining)],
            timelineRevision: revision, favoriteUIDs: changedFavorites, coordinates: [], smartSearch: nil)
        let after = SmartSearchContentIdentity(timelineRevision: revision, favoriteUIDs: changedFavorites)
        #expect(
            !scheduler.discovery.displayableSuggestions(content: after, snapshot: nil).contains {
                $0.id == selected.id
            }, "the invalidated row stays hidden")
        #expect(scheduler.discovery.rebind(selected, content: after, snapshot: nil) == .pending)

        search.end()
        for _ in 0..<200 where scheduler.discovery.settledContent != after {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case .keep(let fresh) = scheduler.discovery.rebind(selected, content: after, snapshot: nil) else {
            Issue.record("the selected suggestion must rebind to its replacement")
            return
        }
        #expect(fresh.matchingUIDs == changedFavorites)
    }

    /// A metadata-only pass keeps its remaining rows and never replaces invalidated ones, so the selection must
    /// not wait for a refresh that cannot come. This also holds when the model fails after the invalidation.
    @Test(arguments: [false, true]) func unavailableModelDropsAnInvalidatedSelection(
        failsAfterInvalidation: Bool
    ) async throws {
        let start = Date(timeIntervalSince1970: 1_718_413_200)
        let items = (0..<20).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "item-\($0)"),
                captureTime: start.addingTimeInterval(Double($0) * 600),
                mediaType: $0 % 4 == 0 ? "video/mp4" : "image/jpeg")
        }
        let favorites = Set(items.prefix(8).map(\.uid))
        let missingModel = MLSmartSearchSnapshot(
            isEnabled: true, selectedModelID: MLModelID("visual-model"),
            phase: .notInstalled(downloadable: false), installedModelBytes: 0, availableModels: [],
            isSearchAvailable: false, indexingState: .idle)
        let complete = visualSnapshot(settled: 20, ready: true)
        try #require(!missingModel.permitsAutomaticSuggestionGeneration)
        try #require(missingModel.permitsAutomaticSuggestionMetadata)
        try #require(complete.permitsAutomaticSuggestionGeneration)
        let runtime = LibraryRuntimeState()
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { scheduler.reset() }
        func apply(favorites: Set<PhotoUID>, snapshot: MLSmartSearchSnapshot) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: start, title: "", items: items)], timelineRevision: 1,
                favoriteUIDs: favorites, coordinates: [], snapshot: snapshot, indexedAssetCount: { 0 },
                searchEvidence: nil)
        }
        let initial = failsAfterInvalidation ? complete : missingModel
        apply(favorites: favorites, snapshot: initial)
        for _ in 0..<200 where scheduler.discovery.settledContent == nil || scheduler.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        let before = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: favorites)
        let selected = try #require(
            scheduler.discovery.displayableSuggestions(content: before, snapshot: initial).first {
                $0.kind == .favorites
            })

        let changedFavorites = favorites.subtracting([items[0].uid])
        let after = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: changedFavorites)
        if failsAfterInvalidation {
            // The selection waits for a full refresh, but the model fails before that refresh can run.
            let search = runtime.beginActivity(.search)
            apply(favorites: changedFavorites, snapshot: complete)
            #expect(scheduler.discovery.rebind(selected, content: after, snapshot: complete) == .pending)
            apply(favorites: changedFavorites, snapshot: missingModel)
            search.end()
        } else {
            apply(favorites: changedFavorites, snapshot: missingModel)
        }
        for _ in 0..<200 where scheduler.discovery.settledContent == nil || scheduler.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(
            !scheduler.discovery.displayableSuggestions(content: after, snapshot: missingModel).isEmpty,
            "the metadata-only pass keeps the remaining valid rows")
        #expect(scheduler.discovery.rebind(selected, content: after, snapshot: missingModel) == .drop)
    }

    @Test func emptyLibraryRemovesPreviouslyPublishedConcepts() async throws {
        let probe = EvidenceProbe()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            nil
        }
        defer { scheduler.reset() }
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
            timelineRevision: 1, favoriteUIDs: [], coordinates: [],
            snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
            searchEvidence: { await probe.query(sensitive: items[0].uid, conceptUIDs: items.map(\.uid)) })
        for _ in 0..<200 where !scheduler.discovery.lastRefreshCompleted { try await Task.sleep(for: .milliseconds(5)) }
        try #require(scheduler.discovery.forYou.contains { $0.kind == .concept })
        scheduler.update(
            sections: [], timelineRevision: 2, favoriteUIDs: [], coordinates: [],
            snapshot: visualSnapshot(settled: 0, ready: true), indexedAssetCount: { 0 }, searchEvidence: nil)
        for _ in 0..<200 where scheduler.discovery.computedContent?.timelineRevision != 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(scheduler.discovery.forYou.isEmpty)
        #expect(scheduler.discovery.chips.isEmpty)
    }

    @Test func changedInventoryCannotReuseEvidenceFromAnotherSuggestionScope() async throws {
        let cache = SnapshotCache()
        let probe = EvidenceProbe()
        let items = (0..<9).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        func apply(_ scheduler: SmartSearchDiscoveryScheduler, count: Int) {
            let current = Array(items.prefix(count))
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: current)],
                timelineRevision: 1, favoriteUIDs: Set(current.map(\.uid)), coordinates: [],
                snapshot: visualSnapshot(settled: 9, ready: true), indexedAssetCount: { 9 },
                searchEvidence: { await probe.query(sensitive: items[0].uid, scanned: Set(current.map(\.uid))) },
                cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        apply(first, count: 8)
        for _ in 0..<200 where await cache.saves < 1 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await cache.saves == 1)
        first.reset()
        let second = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        defer { second.reset() }
        apply(second, count: 9)
        for _ in 0..<200 where await cache.saves < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(
            await probe.calls == 2,
            "a changed library scope needs fresh evidence even when the model index is unchanged")
    }

    @Test func sameCountLocationReplacementUpdatesSuggestions() async throws {
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
            latitude, _ in
            latitude > 45 ? "Vienna" : "Rome"
        }
        defer { scheduler.reset() }
        func apply(latitude: Double, placeRevision: Int) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                timelineRevision: 1, favoriteUIDs: [],
                coordinates: items.map {
                    PhotoCoordinate(uid: $0.uid, latitude: latitude, longitude: 16, date: $0.captureTime)
                }, snapshot: .disabled, indexedAssetCount: { 0 }, searchEvidence: nil,
                placeRevision: placeRevision)
        }
        apply(latitude: 48, placeRevision: 1)
        for _ in 0..<200 where !scheduler.discovery.lastRefreshCompleted { try await Task.sleep(for: .milliseconds(5)) }
        try #require(scheduler.discovery.forYou.contains { $0.title == "Vienna" })
        apply(latitude: 42, placeRevision: 2)
        for _ in 0..<200 where !scheduler.discovery.forYou.contains(where: { $0.title == "Rome" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(scheduler.discovery.forYou.contains { $0.title == "Rome" })
        #expect(!scheduler.discovery.forYou.contains { $0.title == "Vienna" })
    }

    @Test func disablingMapAndPlacesRemovesPlaceSuggestionsButKeepsOtherRows() async throws {
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let coordinates = items.map {
            PhotoCoordinate(uid: $0.uid, latitude: 48, longitude: 16, date: $0.captureTime)
        }
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
            _, _ in "Vienna"
        }
        defer { scheduler.reset() }
        func apply(enabled: Bool) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                timelineRevision: 1, favoriteUIDs: Set(items.map(\.uid)),
                coordinates: MapAndPlacesPolicy.suggestionCoordinates(coordinates, enabled: enabled),
                snapshot: .disabled, indexedAssetCount: { 0 }, searchEvidence: nil)
        }
        apply(enabled: true)
        for _ in 0..<200 where !scheduler.discovery.forYou.contains(where: { $0.title == "Vienna" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(scheduler.discovery.forYou.contains { $0.title == "Vienna" })
        apply(enabled: false)
        for _ in 0..<200 where scheduler.discovery.forYou.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!scheduler.discovery.forYou.contains { $0.title == "Vienna" })
        #expect(scheduler.discovery.forYou.contains { $0.kind == .favorites })
    }

    @Test func metadataSuggestionsSurviveRelaunchWithoutVisualEvidence() async throws {
        let cache = SnapshotCache()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        func apply(_ scheduler: SmartSearchDiscoveryScheduler, reversed: Bool) {
            scheduler.update(
                sections: [
                    TimelineSection(id: "all", date: Date(), title: "", items: reversed ? items.reversed() : items)
                ],
                timelineRevision: reversed ? 1 : 50, favoriteUIDs: Set(items.map(\.uid)), coordinates: [],
                snapshot: .disabled, indexedAssetCount: { 0 }, searchEvidence: nil,
                cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        apply(first, reversed: false)
        for _ in 0..<200 where await cache.data == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await cache.data != nil)
        let expected = first.discovery.forYou
        try #require(expected.contains { !$0.representativeUIDs.isEmpty })
        first.reset()
        let runtime = LibraryRuntimeState()
        runtime.update { $0.activeSearchCount = 1 }
        let second = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { second.reset() }
        apply(second, reversed: true)
        for _ in 0..<200 where !second.discovery.hasComputed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(second.discovery.forYou == expected)
        #expect(await cache.saves == 1, "restoration must not regenerate the collection")
    }

    @Test func retiredCacheReadCannotPublishAndReacquiresAuthority() async throws {
        let cache = SnapshotCache()
        let item = PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "a"), captureTime: Date(), mediaType: "image/jpeg")
        let sections = [TimelineSection(id: "all", date: Date(), title: "", items: [item])]
        func apply(_ scheduler: SmartSearchDiscoveryScheduler) {
            scheduler.update(
                sections: sections, timelineRevision: 1, favoriteUIDs: [item.uid], coordinates: [],
                snapshot: .disabled, indexedAssetCount: { 0 }, searchEvidence: nil,
                cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        apply(first)
        for _ in 0..<200 where await cache.saves == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await cache.saves == 1)
        first.reset()
        await cache.retireNextRead()
        let runtime = LibraryRuntimeState()
        runtime.update { $0.activeSearchCount = 1 }
        let second = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { second.reset() }
        apply(second)
        for _ in 0..<200 where await cache.reads < 3 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await cache.reads == 3, "retired authority must be reacquired")
        #expect(!second.discovery.hasComputed, "retired bytes must never become visible")
        runtime.update { $0.activeSearchCount = 0 }
        for _ in 0..<200 where await cache.saves < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await cache.saves == 2, "the current lease must still permit a fresh completed snapshot")
        #expect(second.discovery.hasComputed)
    }

    @Test func removingSuggestionDurationPreservesLoopingPlayback() {
        let item = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "loop"), captureTime: .distantPast, mediaType: "image/heic",
            isLivePhoto: true, isLoopingLivePhoto: true, relatedVideoID: "edited", durationSeconds: 3)
        let normalized = SmartSearchDiscoveryPersistence.suggestionItem(item)
        #expect(normalized.isLoopingLivePhoto)
        #expect(normalized.isLivePhoto)
        #expect(normalized.relatedVideoID == item.relatedVideoID)
        #expect(normalized.durationSeconds == nil)
    }

    @Test func contentFingerprintIgnoresTimelineOrderingButDetectsDeletion() throws {
        let now = Date()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: now, mediaType: "image/jpeg")
        }
        func fingerprint(_ items: [PhotoItem]) throws -> Data {
            try SmartSearchDiscoveryPersistence.fingerprint(
                sections: [TimelineSection(id: "all", date: now, title: "", items: items)],
                favorites: [], coordinates: [], now: now)
        }
        #expect(try fingerprint(items) == fingerprint(items.reversed()))
        #expect(try fingerprint(items) != fingerprint(Array(items.dropLast())))
    }

    /// Saved suggestions stay valid across the update only while both fingerprints keep their bytes.
    @Test func bothFingerprintsFromOnePassKeepTheSavedFormat() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        let items = (0..<8).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "\(7 - $0)"), captureTime: now.addingTimeInterval(Double($0)),
                mediaType: "image/jpeg")
        }
        let sections = [TimelineSection(id: "all", date: now, title: "", items: items)]
        let favorites: Set = [items[2].uid]
        let coordinates = [PhotoCoordinate(uid: items[1].uid, latitude: 48.2, longitude: 16.3, date: now)]
        let both = try SmartSearchDiscoveryPersistence.fingerprints(
            sections: sections, favorites: favorites, coordinates: coordinates, now: now, calendar: calendar,
            locale: Locale(identifier: "de_AT"))

        #expect(
            both.content
                == (try SmartSearchDiscoveryPersistence.fingerprint(
                    sections: sections, favorites: favorites, coordinates: coordinates, now: now, calendar: calendar,
                    locale: Locale(identifier: "de_AT"))))
        #expect(both.assets == (try SmartSearchDiscoveryPersistence.assetFingerprint(sections: sections)))
        #expect(
            both.assets.map { String(format: "%02x", $0) }.joined()
                == "146fc7a30bf45d23de138afeb6608a3122c7594ff0a2b9e2da9755b6058eaabe")
    }

    @Test func changedPhotosMatchAComparisonOfTheWholeLibrary() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func item(_ index: Int, mediaType: String = "image/jpeg", duration: Double? = nil) -> PhotoItem {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "\(index)"), captureTime: base.addingTimeInterval(Double(index)),
                mediaType: mediaType, durationSeconds: duration)
        }
        func sections(_ items: [PhotoItem]) -> [TimelineSection] {
            stride(from: 0, to: items.count, by: 40).map {
                TimelineSection(id: "\($0)", date: base, title: "", items: Array(items[$0..<min($0 + 40, items.count)]))
            }
        }
        func wholeLibrary(_ previous: [PhotoItem], _ current: [PhotoItem]) -> Set<PhotoUID> {
            let index = Dictionary(
                current.map { ($0.uid, SmartSearchDiscoveryPersistence.suggestionItem($0)) },
                uniquingKeysWith: { first, _ in first })
            return Set(
                previous.filter { index[$0.uid] != SmartSearchDiscoveryPersistence.suggestionItem($0) }.map(\.uid))
        }
        let original = (0..<200).map { item($0) }
        var edited = original
        edited[100] = item(100, mediaType: "image/heic")
        var deletedAndAdded = original
        deletedAndAdded.remove(at: 57)
        deletedAndAdded.append(item(900))
        var reordered = original
        reordered.swapAt(10, 190)
        var learnedDuration = original
        learnedDuration[5] = item(5, duration: 12)
        let cases: [[PhotoItem]] = [
            original, Array(original.dropFirst(3)), original + [item(901), item(902)], [item(903)] + original,
            edited, deletedAndAdded, reordered, learnedDuration, original.reversed(), [],
        ]
        for current in cases {
            #expect(
                SmartSearchDiscoveryScheduler.changedPhotos(from: sections(original), to: sections(current))
                    == wholeLibrary(original, current))
            #expect(
                SmartSearchDiscoveryScheduler.changedPhotos(from: sections(current), to: sections(original))
                    == wholeLibrary(current, original))
        }
    }

    @Test func lowPowerDefersCheckingSavedSuggestionsAgainstChangedContent() async throws {
        let probe = EvidenceProbe()
        let cache = SnapshotCache()
        let runtime = LibraryRuntimeState()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { scheduler.reset() }
        func apply(revision: UInt64) {
            let library = revision == 1 ? items : Array(items.dropLast())
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: library)],
                timelineRevision: revision, favoriteUIDs: [], coordinates: [],
                snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
                searchEvidence: { await probe.query(sensitive: items[0].uid, conceptUIDs: items.map(\.uid)) },
                cacheAccess: { await cache.access() })
        }
        apply(revision: 1)
        for _ in 0..<400 where await cache.saves < 1 || scheduler.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await cache.saves == 1)
        let reads = await cache.reads

        runtime.update { $0.isLowPowerMode = true }
        apply(revision: 2)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await cache.reads == reads, "changed content waits instead of reading every photo again")
        #expect(scheduler.discovery.hasComputed, "the shown rows stay")

        runtime.update { $0.isLowPowerMode = false }
        for _ in 0..<400 where await cache.saves < 2 || scheduler.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await cache.reads > reads)
        #expect(await cache.saves == 2)
    }

    @Test func learnedVideoDurationDoesNotInvalidateSavedSuggestions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let item = PhotoItem(uid: .init(volumeID: "v", nodeID: "video"), captureTime: now, mediaType: "video/mp4")
        #expect(store.save([item]).succeeded)
        #expect(store.updateDurations([item.uid: 42.75]).succeeded)
        #expect(store.save([item]).succeeded)
        let restored = try store.load()
        #expect(restored.first?.durationSeconds == 42.75)
        func fingerprint(_ items: [PhotoItem]) throws -> Data {
            try SmartSearchDiscoveryPersistence.fingerprint(
                sections: [TimelineSection(id: "all", date: now, title: "", items: items)], favorites: [],
                coordinates: [], now: now)
        }
        #expect(
            try fingerprint(restored) == fingerprint([item]),
            "learned playback duration is absent from server rows and irrelevant to suggestions")
    }

    @Test(arguments: [0, 55]) func waitingWithCompletedWorkCanGenerateSuggestions(deferred: Int) async throws {
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            nil
        }
        defer { scheduler.reset() }
        let probe = EvidenceProbe()
        let coverage = MLIndexCoverage(total: 100, indexed: 100, permanentlyUnindexable: 0)
        let progress = MLSmartSearchAggregateProgress(
            totalWorkUnits: 200, settledWorkUnits: 200 - deferred, permanentlyUnavailableAssets: 0,
            deferredWorkUnits: deferred)
        scheduler.update(
            sections: [], timelineRevision: 1, favoriteUIDs: [], coordinates: [],
            snapshot: MLSmartSearchSnapshot(
                isEnabled: true, selectedModelID: MLModelID("visual-model"), phase: .waiting(coverage),
                installedModelBytes: 0, availableModels: [], isSearchAvailable: true, indexingState: .waiting(progress)),
            indexedAssetCount: { 100 },
            searchEvidence: { await probe.query(sensitive: PhotoUID(volumeID: "v", nodeID: "sensitive")) })
        for _ in 0..<200 where await probe.calls == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await probe.calls == 1, "waiting is not active indexing and must not indefinitely suppress suggestions")
        // A retry quantum must not discard completed evidence or regenerate the same collection.
        scheduler.update(
            sections: [], timelineRevision: 1, favoriteUIDs: [], coordinates: [],
            snapshot: MLSmartSearchSnapshot(
                isEnabled: true, selectedModelID: MLModelID("visual-model"), phase: .waiting(coverage),
                installedModelBytes: 0, availableModels: [], isSearchAvailable: true, indexingState: .indexing(progress)
            ),
            indexedAssetCount: { 100 },
            searchEvidence: { await probe.query(sensitive: PhotoUID(volumeID: "v", nodeID: "sensitive")) })
        try await Task.sleep(for: .milliseconds(25))
        #expect(await probe.calls == 1)
    }

    /// The saved rows of a library that changed since (a running backup adds photos) come back at once, without
    /// inference. They stay provisional: not settled, never saved again, replaced by the next refresh.
    @Test func relaunchWithAChangedLibraryShowsTheSavedSuggestionsAsProvisionalRows() async throws {
        let probe = EvidenceProbe()
        let cache = SnapshotCache()
        let items = (0..<9).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let saved = Array(items.prefix(8))
        func apply(
            _ scheduler: SmartSearchDiscoveryScheduler, library: [PhotoItem], revision: UInt64,
            libraryIsSettled: Bool
        ) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: library)],
                timelineRevision: revision, favoriteUIDs: Set(saved.map(\.uid)), coordinates: [],
                snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
                searchEvidence: {
                    await probe.query(
                        sensitive: items[0].uid, conceptUIDs: saved.map(\.uid), scanned: Set(library.map(\.uid)))
                },
                libraryIsSettled: libraryIsSettled, cacheContentIsSettled: true,
                cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        apply(first, library: saved, revision: 1, libraryIsSettled: true)
        try await waitUntilHangLimit { first.discovery.lastRefreshCompleted && !first.isRefreshing }
        try #require(first.discovery.lastRefreshCompleted && !first.isRefreshing)
        try #require(first.discovery.forYou.contains { $0.kind == .concept })
        first.reset()

        let runtime = LibraryRuntimeState()
        runtime.update { $0.activeSearchCount = 1 }
        let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { relaunched.reset() }
        apply(relaunched, library: items, revision: 2, libraryIsSettled: false)
        for _ in 0..<400 where !relaunched.discovery.hasComputed { try await Task.sleep(for: .milliseconds(5)) }

        try #require(relaunched.discovery.hasComputed, "a changed library must not hide the saved suggestions")
        let content = SmartSearchContentIdentity(timelineRevision: 2, favoriteUIDs: Set(saved.map(\.uid)))
        let shown = relaunched.discovery.forYou(content: content, snapshot: visualSnapshot(settled: 8, ready: true))
        #expect(!shown.isEmpty)
        #expect(await probe.calls == 1, "restoring needs no new scan")
        #expect(!relaunched.discovery.isSettled(content: content), "provisional rows are not a finished refresh")
        #expect(relaunched.discovery.persistedSnapshot() == nil, "provisional rows are never saved as final")
    }

    /// A library change during the session (a backup uploads a photo) must not swap the rows on screen for a
    /// filtered copy of the saved ones: the places stay until a finished refresh replaces them.
    @Test func aLibraryChangeDuringTheSessionKeepsTheRowsOnScreen() async throws {
        let cache = SnapshotCache()
        let probe = EvidenceProbe()
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        // Photos months apart give date rows next to the place row.
        let items = (0..<9).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "\($0)"),
                captureTime: captured.addingTimeInterval(Double($0) * 40 * 86_400), mediaType: "image/jpeg")
        }
        let coordinates = items.map {
            PhotoCoordinate(uid: $0.uid, latitude: 20, longitude: 30, date: $0.captureTime)
        }
        let visual = visualSnapshot(settled: 8, ready: true)
        let runtime = LibraryRuntimeState()
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in "Place" }
        defer { scheduler.reset() }
        func apply(_ library: [PhotoItem], revision: UInt64, libraryIsSettled: Bool) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: captured, title: "", items: library)],
                timelineRevision: revision, favoriteUIDs: [], coordinates: coordinates,
                snapshot: visual, indexedAssetCount: { 8 },
                searchEvidence: {
                    await probe.query(
                        sensitive: items[0].uid, conceptUIDs: items.prefix(8).map(\.uid),
                        scanned: Set(items.map(\.uid)))
                },
                libraryIsSettled: libraryIsSettled, cacheContentIsSettled: true,
                cacheAccess: { await cache.access() })
        }
        apply(Array(items.prefix(8)), revision: 1, libraryIsSettled: true)
        try await waitUntilHangLimit { scheduler.discovery.lastRefreshCompleted && !scheduler.isRefreshing }
        try #require(await cache.saves >= 1)
        let before = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        try #require(
            scheduler.discovery.forYou.contains { $0.kind == .concept },
            "SETUP: rows that a provisional restore would keep")
        try #require(
            scheduler.discovery.resolvableSuggestions(content: before, snapshot: visual).contains { $0.kind == .place })
        let reads = await cache.reads

        runtime.update { $0.activeSearchCount = 1 }
        apply(items, revision: 2, libraryIsSettled: false)
        for _ in 0..<400 where await cache.reads == reads { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await cache.reads > reads, "the changed library read the saved suggestions again")
        try await Task.sleep(for: .milliseconds(100))
        #expect(
            scheduler.discovery.resolvableSuggestions(content: before, snapshot: visual).contains { $0.kind == .place },
            "the places on screen stay until a finished refresh replaces them")
    }

    /// Saved rows for the exact same content restore as final even while rows are on screen: a photo that changed
    /// and changed back leaves its rows unsettled until the saved ones settle them again.
    @Test func unchangedContentSettlesTheRowsOnScreenAgain() async throws {
        let cache = SnapshotCache()
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: captured, mediaType: "image/jpeg")
        }
        var edited = items
        edited[3] = PhotoItem(
            uid: items[3].uid, captureTime: captured.addingTimeInterval(86_400), mediaType: "image/jpeg")
        let coordinates = items.map { PhotoCoordinate(uid: $0.uid, latitude: 20, longitude: 30, date: captured) }
        let runtime = LibraryRuntimeState()
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in "Place" }
        defer { scheduler.reset() }
        func apply(_ library: [PhotoItem], revision: UInt64, libraryIsSettled: Bool) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: captured, title: "", items: library)],
                timelineRevision: revision, favoriteUIDs: [], coordinates: coordinates, snapshot: .disabled,
                indexedAssetCount: { 0 }, searchEvidence: nil, libraryIsSettled: libraryIsSettled,
                cacheContentIsSettled: true, cacheAccess: { await cache.access() })
        }
        apply(items, revision: 1, libraryIsSettled: true)
        try await waitUntilHangLimit { scheduler.discovery.lastRefreshCompleted && !scheduler.isRefreshing }
        try #require(await cache.saves >= 1)
        runtime.update { $0.activeSearchCount = 1 }

        apply(edited, revision: 2, libraryIsSettled: false)
        func identity(_ revision: UInt64) -> SmartSearchContentIdentity {
            SmartSearchContentIdentity(timelineRevision: revision, favoriteUIDs: [])
        }
        try #require(!scheduler.discovery.isSettled(content: identity(2)), "SETUP: the change unsettled the rows")
        let reads = await cache.reads
        apply(items, revision: 3, libraryIsSettled: false)
        for _ in 0..<400 where await cache.reads == reads { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await cache.reads > reads)
        try await Task.sleep(for: .milliseconds(100))
        #expect(scheduler.discovery.isSettled(content: identity(3)))
    }

    @Test func provisionalRowsNeverNameAPhotoThatLeftTheLibrary() async throws {
        let probe = EvidenceProbe()
        let cache = SnapshotCache()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let removed = items[7].uid
        func apply(_ scheduler: SmartSearchDiscoveryScheduler, library: [PhotoItem], revision: UInt64) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: library)],
                timelineRevision: revision, favoriteUIDs: Set(items.prefix(7).map(\.uid)), coordinates: [],
                snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
                searchEvidence: {
                    await probe.query(
                        sensitive: items[0].uid, conceptUIDs: items.prefix(7).map(\.uid),
                        scanned: Set(items.map(\.uid)))
                },
                libraryIsSettled: revision == 1, cacheContentIsSettled: true,
                cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        apply(first, library: items, revision: 1)
        try await waitUntilHangLimit { first.discovery.lastRefreshCompleted && !first.isRefreshing }
        try #require(first.discovery.lastRefreshCompleted && !first.isRefreshing)
        first.reset()

        let runtime = LibraryRuntimeState()
        runtime.update { $0.activeSearchCount = 1 }
        let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { relaunched.reset() }
        apply(relaunched, library: Array(items.prefix(7)), revision: 2)
        for _ in 0..<400 where !relaunched.discovery.hasComputed { try await Task.sleep(for: .milliseconds(5)) }

        try #require(relaunched.discovery.hasComputed)
        let rows = relaunched.discovery.forYou + relaunched.discovery.chips
        try #require(!rows.isEmpty)
        for row in rows {
            #expect(!row.representativeUIDs.contains(removed))
            #expect(row.matchingUIDs?.contains(removed) != true)
        }
    }

    /// Saved rows belong to the Smart Search model that computed them. Another model restores nothing,
    /// also not as provisional rows.
    @Test func rowsOfAnotherSmartSearchModelNeverRestore() async throws {
        let probe = EvidenceProbe()
        let cache = SnapshotCache()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let sections = [TimelineSection(id: "all", date: Date(), title: "", items: items)]
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        first.update(
            sections: sections, timelineRevision: 1, favoriteUIDs: [], coordinates: [],
            snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
            searchEvidence: { await probe.query(sensitive: items[0].uid, conceptUIDs: items.map(\.uid)) },
            cacheAccess: { await cache.access() })
        try await waitUntilHangLimit { first.discovery.lastRefreshCompleted && !first.isRefreshing }
        try #require(first.discovery.lastRefreshCompleted)
        try #require(await cache.saves >= 1, "the first launch saved its suggestions")
        first.reset()
        let readsBefore = await cache.reads

        let runtime = LibraryRuntimeState()
        runtime.update { $0.activeSearchCount = 1 }
        let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { relaunched.reset() }
        let progress = MLSmartSearchAggregateProgress(
            totalWorkUnits: 8, settledWorkUnits: 8, permanentlyUnavailableAssets: 0)
        let coverage = MLIndexCoverage(total: 8, indexed: 8, permanentlyUnindexable: 0)
        let otherModel = MLSmartSearchSnapshot(
            isEnabled: true, selectedModelID: MLModelID("other-model"), phase: .ready(coverage),
            installedModelBytes: 0, availableModels: [], isSearchAvailable: true, indexingState: .ready(progress))
        relaunched.update(
            sections: sections, timelineRevision: 2, favoriteUIDs: [], coordinates: [], snapshot: otherModel,
            indexedAssetCount: { 8 }, searchEvidence: nil, libraryIsSettled: false, cacheContentIsSettled: true,
            cacheAccess: { await cache.access() })
        for _ in 0..<400 where await cache.reads == readsBefore { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await cache.reads > readsBefore, "the relaunch read the saved suggestions")
        try await Task.sleep(for: .milliseconds(200))
        #expect(!relaunched.discovery.hasComputed)
        #expect(relaunched.discovery.forYou.isEmpty)
    }

    @Test func placePolicyFingerprintKeepsTheExactSaltedDigest() throws {
        struct Content: Encodable {
            let items: [PhotoItem]
            let favorites: [PhotoUID]
            let coordinates: [PhotoCoordinate]
            let day: Date
            let calendar: String
            let timeZone: String
            let locale: String
        }
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        let item = PhotoItem(
            uid: PhotoUID(volumeID: "test", nodeID: "salted"), captureTime: captured, mediaType: "image/jpeg")
        let points = [PhotoCoordinate(uid: item.uid, latitude: 20, longitude: 30, date: captured)]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let locale = Locale(identifier: "en_US")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(
            Content(
                items: [item], favorites: [item.uid], coordinates: points, day: calendar.startOfDay(for: captured),
                calendar: String(describing: calendar.identifier), timeZone: calendar.timeZone.identifier,
                locale: locale.identifier + "|" + Locale.preferredLanguages.joined(separator: "|")))
        let expected = Data(SHA256.hash(data: Data("place-evidence-v1|".utf8) + data))
        let actual = try SmartSearchDiscoveryPersistence.fingerprint(
            sections: [TimelineSection(id: "all", date: captured, title: "", items: [item])],
            favorites: [item.uid], coordinates: points, now: captured, calendar: calendar, locale: locale)
        #expect(actual == expected)
    }

    @Test func legacyPlacePolicyCannotRestoreRowsBeforeNewCuration() async throws {
        let cache = SnapshotCache()
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "test", nodeID: "\($0)"), captureTime: captured, mediaType: "image/jpeg")
        }
        let sections = [TimelineSection(id: "all", date: captured, title: "", items: items)]
        let coordinates = items.map { PhotoCoordinate(uid: $0.uid, latitude: 20, longitude: 30, date: captured) }
        func apply(_ scheduler: SmartSearchDiscoveryScheduler) {
            scheduler.update(
                sections: sections, timelineRevision: 1, favoriteUIDs: [], coordinates: coordinates,
                snapshot: .disabled, indexedAssetCount: { 0 }, searchEvidence: nil,
                cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            "Place"
        }
        apply(first)
        for _ in 0..<200 where await cache.saves == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let saved = try PropertyListDecoder().decode(
            SmartSearchDiscoveryPersistence.self, from: try #require(await cache.data))
        try #require(saved.snapshot.candidates.contains { $0.kind == .place })
        first.reset()

        // This is the exact pre-filter fingerprint payload, with no policy salt.
        struct LegacyContent: Encodable {
            let items: [PhotoItem]
            let favorites: [PhotoUID] = []
            let coordinates: [PhotoCoordinate]
            let day = Calendar.current.startOfDay(for: Date())
            let calendar = String(describing: Calendar.current.identifier)
            let timeZone = Calendar.current.timeZone.identifier
            let locale = Locale.current.identifier + "|" + Locale.preferredLanguages.joined(separator: "|")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let legacy = Data(SHA256.hash(data: try encoder.encode(LegacyContent(items: items, coordinates: coordinates))))
        await cache.save(
            try SmartSearchDiscoveryPersistence(
                version: saved.version, modelKey: saved.modelKey, fingerprint: legacy,
                snapshot: saved.snapshot, evidence: saved.evidence, assetFingerprint: saved.assetFingerprint
            ).encoded())
        let runtime = LibraryRuntimeState()
        runtime.update { $0.activeSearchCount = 1 }
        let next = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in "Place" }
        defer { next.reset() }
        apply(next)
        for _ in 0..<200 where await cache.reads < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        // Rows that do not depend on the place policy may come back as provisional rows. A place never does.
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        let restored = next.discovery.resolvableSuggestions(content: content, snapshot: .disabled)
        #expect(!restored.contains { $0.kind == .place || $0.kind == .placeSeason })
        let shown = next.discovery.forYou + next.discovery.chips
        #expect(!shown.contains { $0.kind == .place || $0.kind == .placeSeason })
    }

    @Test func disabledSmartSearchNamesOnlyEligibleCoordinatesAndReusesTheIndexEvidence() async throws {
        let coordinates = (0..<60).flatMap { offset in
            let captured = Date(timeIntervalSince1970: 1_700_000_000 + Double(offset / 2 * 7) * 86_400)
            return [
                PhotoCoordinate(
                    uid: PhotoUID(volumeID: "test", nodeID: "fixed-\(offset)"),
                    latitude: 20.123456789, longitude: 30.123456789, date: captured),
                PhotoCoordinate(
                    uid: PhotoUID(volumeID: "test", nodeID: "gps-\(offset)"),
                    latitude: -20 + Double(offset) * 0.0001, longitude: -30, date: captured),
            ]
        }
        let items = coordinates.map { PhotoItem(uid: $0.uid, captureTime: $0.date, mediaType: "image/jpeg") }
        let evidence = PhotoPlaceEvidence(coordinates: coordinates)
        let placeProbe = PlaceRequestProbe()
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { lat, _ in
            await placeProbe.name(latitude: lat)
        }
        defer { scheduler.reset() }
        scheduler.update(
            sections: [TimelineSection(id: "all", date: items[0].captureTime, title: "", items: items)],
            timelineRevision: 1, favoriteUIDs: [], coordinates: coordinates, snapshot: .disabled,
            indexedAssetCount: { 0 }, searchEvidence: nil, locationEvidence: evidence)
        for _ in 0..<200 where !scheduler.discovery.lastRefreshCompleted {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(scheduler.discovery.lastRefreshCompleted)
        let namedLatitudes = await placeProbe.latitudes
        #expect(namedLatitudes.count == 1 && namedLatitudes.allSatisfy { $0 < 0 })
        #if DEBUG
            #expect(evidence.hasAnalyzed)
        #endif
        let places = scheduler.discovery.forYou.filter { $0.kind == .place || $0.kind == .placeSeason }
        #expect(!places.isEmpty)
        #expect(places.allSatisfy { $0.matchingUIDs?.allSatisfy { $0.nodeID.hasPrefix("gps-") } == true })
    }

    private actor PlaceRequestProbe {
        var latitudes: [Double] = []
        func name(latitude: Double) -> String {
            latitudes.append(latitude)
            return "Place"
        }
    }

    private actor SnapshotCache {
        var data: Data?
        var failuresRemaining = 0
        var saves = 0
        var reads = 0
        var retiresNextRead = false
        var leasesEnded = false
        func retireNextRead() { retiresNextRead = true }
        /// Ends every lease that was granted, also those that a restore is already using.
        func endLeases() { leasesEnded = true }
        func failNextSave(count: Int = 1) { failuresRemaining = count }
        func access() -> MLSearchSuggestionCacheAccess {
            reads += 1
            let current = !retiresNextRead
            retiresNextRead = false
            return MLSearchSuggestionCacheAccess(
                data: data,
                isCurrent: {
                    let ended = await self.leasesEnded
                    return current && !ended
                },
                save: { data in
                    await self.noteSave()
                    if await self.takeFailure() { throw CocoaError(.fileWriteUnknown) }
                    await self.save(data)
                })
        }
        private func noteSave() { saves += 1 }
        private func takeFailure() -> Bool {
            guard failuresRemaining > 0 else { return false }
            failuresRemaining -= 1
            return true
        }
        func save(_ data: Data) { self.data = data }
    }

    nonisolated private static let offState = MLSearchFirstPaintState(
        isEnabled: false, selectedModelID: nil, activatedRevision: nil)
    nonisolated private static let visualState = MLSearchFirstPaintState(
        isEnabled: true, selectedModelID: MLModelID("visual-model"), activatedRevision: "rev1")

    #if DEBUG
        /// The lifecycle's first-paint record and lease, with the search state that the lifecycle reports. A lease is
        /// current while the lifecycle's state equals the state it was granted for.
        private actor FirstPaintStore {
            var data: Data?
            var saves = 0
            private(set) var state: MLSearchFirstPaintState
            private var current: Bool
            /// Runs once, inside the next answer about the lease, after the answer was read: a state change and an input
            /// that arrive while the check runs.
            private var duringNextCheck: (@MainActor @Sendable () async -> Void)?

            init(_ data: Data? = nil, state: MLSearchFirstPaintState = offState, current: Bool = true) {
                self.data = data
                self.state = state
                self.current = current
            }

            func access(readsRecord: Bool) -> MLSearchFirstPaintAccess {
                let leaseState = state
                return MLSearchFirstPaintAccess(
                    data: readsRecord ? data : nil, state: leaseState,
                    isCurrent: { await self.isCurrent(leaseState) },
                    save: { payload in
                        guard await self.isCurrentNow(leaseState) else { throw MLSmartSearchQueryError.staleEpoch }
                        await self.save(payload)
                    })
            }

            private func isCurrentNow(_ leaseState: MLSearchFirstPaintState) -> Bool { current && state == leaseState }

            /// Reads the answer first, then runs the hook, so the answer can be older than the state afterwards.
            private func isCurrent(_ leaseState: MLSearchFirstPaintState) async -> Bool {
                let answer = isCurrentNow(leaseState)
                if let hook = duringNextCheck {
                    duringNextCheck = nil
                    await hook()
                }
                return answer
            }

            func runDuringNextCheck(_ hook: @escaping @MainActor @Sendable () async -> Void) { duringNextCheck = hook }
            func retire() { current = false }
            /// The lifecycle activates another model revision: leases of the earlier state end.
            func changeState(to next: MLSearchFirstPaintState) { state = next }
            private func save(_ payload: Data) {
                saves += 1
                data = payload
            }
            func clear() { data = nil }
        }

        /// A cold start shows the saved rows before the favorites and the full snapshot are read, and the full restore
        /// replaces them with rows that carry their result sets. A launch that has only the full snapshot writes the
        /// saved rows once.
        @Test func coldStartShowsSavedRowsBeforeTheFavoritesAndTheFullRestore() async throws {
            let cache = SnapshotCache()
            let store = FirstPaintStore()
            let items = SmartSearchPreviewWarmTests.summerItems
            func apply(
                _ scheduler: SmartSearchDiscoveryScheduler, cacheContentIsSettled: Bool, libraryIsSettled: Bool
            ) {
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                    timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                    indexedAssetCount: { 0 }, searchEvidence: nil, libraryIsSettled: libraryIsSettled,
                    cacheContentIsSettled: cacheContentIsSettled, firstPaintIsSettled: true,
                    cacheAccess: { await cache.access() }, firstPaintAccess: { await store.access(readsRecord: $0) })
            }
            let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
                nil
            }
            apply(first, cacheContentIsSettled: true, libraryIsSettled: true)
            await first.settleForTesting()
            let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
            let computed = first.discovery.forYou(content: content, snapshot: .disabled)
            let expected = computed.filter { SmartSearchFirstPaint.isEligible($0) && !$0.representativeUIDs.isEmpty }
            try #require(!expected.isEmpty)
            try #require(await store.saves == 1)
            first.reset()
            let readsBeforeRelaunch = await cache.reads

            let runtime = LibraryRuntimeState()
            let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { relaunched.reset() }
            apply(relaunched, cacheContentIsSettled: false, libraryIsSettled: false)
            await relaunched.waitForFirstPaintForTesting()
            let shown = relaunched.discovery.forYou(content: content, snapshot: .disabled)
            #expect(shown.map(\.id) == expected.map(\.id))
            #expect(shown.allSatisfy { $0.matchingUIDs == nil })
            #expect(!relaunched.discovery.hasComputed)
            #expect(await cache.reads == readsBeforeRelaunch, "the full snapshot waits for the favorites")

            await store.clear()
            apply(relaunched, cacheContentIsSettled: true, libraryIsSettled: false)
            await relaunched.settleForTesting()
            #expect(relaunched.discovery.firstPaint == nil)
            #expect(relaunched.discovery.forYou(content: content, snapshot: .disabled) == computed)
            await relaunched.waitForFirstPaintForTesting()
            #expect(await store.saves == 2, "an exact restore writes missing saved rows")
            #expect(await store.data != nil)
        }

        /// A record is written only for the search state that computed the result: after Smart Search was turned on
        /// or another model was chosen, the lifecycle reports another state and the write is dropped.
        @Test func savedRowsAreWrittenOnlyForTheStateThatComputedThem() async throws {
            let cache = SnapshotCache()
            let store = FirstPaintStore(state: Self.visualState)
            let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
                _, _ in
                nil
            }
            defer { scheduler.reset() }
            scheduler.update(
                sections: [
                    TimelineSection(id: "all", date: Date(), title: "", items: SmartSearchPreviewWarmTests.summerItems)
                ],
                timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled, indexedAssetCount: { 0 },
                searchEvidence: nil, cacheAccess: { await cache.access() },
                firstPaintAccess: { await store.access(readsRecord: $0) })
            await scheduler.settleForTesting()
            try #require(await cache.saves == 1)
            #expect(await store.saves == 0)
        }

        /// The state that rows were computed for decides where they are written. After a new model revision was
        /// activated while the result was computed, the write is refused, for a computed result and for an exact restore.
        /// The model stays the same, so only the revision tells the states apart.
        @Test(arguments: [false, true])
        func savedRowsAreNotWrittenUnderALaterRevision(afterExactRestore: Bool) async throws {
            let probe = EvidenceProbe()
            let cache = SnapshotCache()
            let items = (0..<8).map {
                PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
            }
            let sections = [TimelineSection(id: "all", date: Date(), title: "", items: items)]
            let conceptUIDs = items.map(\.uid)
            let sensitive = items[0].uid
            @Sendable func evidence() async -> MLSearchBatchResults {
                await probe.query(sensitive: sensitive, conceptUIDs: conceptUIDs)
            }
            /// `whenRead` runs after the write lease of a restore was taken and the saved result is read; `whenScanned`
            /// runs while a result is computed, after its write lease was taken.
            func apply(
                _ scheduler: SmartSearchDiscoveryScheduler, store: FirstPaintStore,
                whenRead: (@Sendable () async -> Void)? = nil, whenScanned: (@Sendable () async -> Void)? = nil
            ) {
                scheduler.update(
                    sections: sections, timelineRevision: 1, favoriteUIDs: Set(conceptUIDs), coordinates: [],
                    snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
                    searchEvidence: { @Sendable in
                        await whenScanned?()
                        return await evidence()
                    },
                    cacheAccess: { @Sendable in
                        let access = await cache.access()
                        await whenRead?()
                        return access
                    },
                    firstPaintAccess: { await store.access(readsRecord: $0) })
            }
            let laterRevision = MLSearchFirstPaintState(
                isEnabled: true, selectedModelID: MLModelID("visual-model"), activatedRevision: "rev2")
            let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
                nil
            }
            defer { first.reset() }
            let firstStore = FirstPaintStore(state: Self.visualState)
            if afterExactRestore {
                apply(first, store: firstStore)
                await first.settleForTesting()
                try #require(await cache.saves == 1)
                try #require(await firstStore.saves == 1)
                first.reset()
                let store = FirstPaintStore(state: Self.visualState)
                let runtime = LibraryRuntimeState()
                runtime.update { $0.activeSearchCount = 1 }
                let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
                defer { relaunched.reset() }
                apply(relaunched, store: store, whenRead: { await store.changeState(to: laterRevision) })
                await relaunched.settleForTesting()
                try #require(relaunched.discovery.hasComputed)
                #expect(
                    await store.saves == 0, "rows restored for the earlier revision are not written for the later one")
            } else {
                apply(first, store: firstStore, whenScanned: { await firstStore.changeState(to: laterRevision) })
                await first.settleForTesting()
                try #require(await cache.saves == 1)
                #expect(await firstStore.saves == 0, "rows of the earlier revision are not written for the later one")
            }
        }

        enum SavedRowsStay: String, CaseIterable {
            case modelListArrives, metadataPassInPlace, passInPrivateModel, completeResult
        }

        /// Saved rows stay through the paths that replace the model that shows them, until a result computes them:
        /// the model list that arrives and changes the persisted key, a pass that publishes in place, and a pass that
        /// a private model publishes. A complete result replaces every saved row, and the replacing model never brings
        /// them back.
        @Test(arguments: SavedRowsStay.allCases) func savedRowsStayUntilAResultComputesThem(
            _ path: SavedRowsStay
        ) async throws {
            let items = SmartSearchPreviewWarmTests.summerItems
            func row(
                _ id: String, _ kind: TimelineSearchSuggestionKind, _ preview: PhotoItem, previews: Bool = true
            ) -> TimelineSearchSuggestion {
                TimelineSearchSuggestion(
                    id: id, query: id, title: id, subtitle: nil, systemImage: "photo", kind: kind,
                    matchingUIDs: [preview.uid], representativeUIDs: previews ? [preview.uid] : [])
            }
            let modelID = path == .modelListArrives ? MLModelCatalog.builtIn.entries[0].id : MLModelID("visual-model")
            func snapshot(models: [MLModelCatalogEntry]) -> MLSmartSearchSnapshot {
                MLSmartSearchSnapshot(
                    isEnabled: true, selectedModelID: modelID, phase: .selectingModel, installedModelBytes: 0,
                    availableModels: models, isSearchAvailable: false, indexingState: .idle)
            }
            let withoutList = snapshot(models: [])
            let ready = visualSnapshot(settled: 8, ready: true)
            let state = MLSearchFirstPaintState(isEnabled: true, selectedModelID: modelID, activatedRevision: "rev1")
            let saved = SmartSearchDiscoveryModel.PersistedSnapshot(
                candidates: [row("concept:dogs", .concept, items[0]), row("trip:saved", .trip, items[1])],
                forYouIDs: ["concept:dogs", "trip:saved"], chipIDs: [], showsSmartSearchHint: false,
                visualAvailability: nil, visualCompletedWhenReady: false, placeNames: [:], placeNamesLocale: "x")
            let store = FirstPaintStore(
                try SmartSearchFirstPaint.make(from: saved, state: state).encoded(), state: state)
            let cache = SnapshotCache()
            let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
                _, _ in
                nil
            }
            defer { scheduler.reset() }
            let cacheAccess: (@Sendable () async -> MLSearchSuggestionCacheAccess?)? =
                path == .modelListArrives ? { @Sendable in await cache.access() } : nil
            func apply(_ snapshot: MLSmartSearchSnapshot?, libraryIsSettled: Bool, cacheContentIsSettled: Bool) {
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                    timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: snapshot,
                    indexedAssetCount: { 0 },
                    searchEvidence: nil, libraryIsSettled: libraryIsSettled,
                    cacheContentIsSettled: cacheContentIsSettled,
                    firstPaintIsSettled: true, cacheAccess: cacheAccess,
                    firstPaintAccess: { await store.access(readsRecord: $0) })
            }
            func shown(_ snapshot: MLSmartSearchSnapshot?) -> [String] {
                scheduler.discovery.forYou(
                    content: SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: []), snapshot: snapshot
                ).map(\.id)
            }
            switch path {
            case .modelListArrives:
                // A provisional restore makes the model computed; then the model list changes the persisted key.
                let withList = snapshot(models: [MLModelCatalog.builtIn.entries[0]])
                let key =
                    "true|"
                    + SmartSearchDiscoveryModel.visualEvidenceKey(
                        timelineRevision: 0, snapshot: withoutList, indexingKey: "persisted")
                let restored = SmartSearchDiscoveryModel.PersistedSnapshot(
                    candidates: [row("trip:restored", .trip, items[2], previews: false)],
                    forYouIDs: ["trip:restored"], chipIDs: [], showsSmartSearchHint: false, visualAvailability: nil,
                    visualCompletedWhenReady: false, placeNames: [:], placeNamesLocale: "x")
                await cache.save(
                    try SmartSearchDiscoveryPersistence(
                        version: SmartSearchDiscoveryPersistence.version, modelKey: key, fingerprint: Data(),
                        snapshot: restored, evidence: nil
                    ).encoded())
                apply(withoutList, libraryIsSettled: false, cacheContentIsSettled: false)
                await scheduler.settleForTesting()
                try #require(shown(withoutList).contains("concept:dogs"))
                apply(withoutList, libraryIsSettled: false, cacheContentIsSettled: true)
                await scheduler.settleForTesting()
                try #require(scheduler.discovery.hasComputed, "a provisional restore makes the model computed")
                apply(withList, libraryIsSettled: false, cacheContentIsSettled: true)
                await scheduler.settleForTesting()
                #expect(shown(withList).contains("concept:dogs"), "the list that arrives keeps the saved concept row")
            case .metadataPassInPlace, .passInPrivateModel:
                // While a model is selected, but not ready, the pass publishes in place; with a ready index and no
                // visual evidence yet it publishes through a private model.
                let current = path == .metadataPassInPlace ? withoutList : ready
                apply(current, libraryIsSettled: false, cacheContentIsSettled: false)
                await scheduler.settleForTesting()
                try #require(shown(current) == ["concept:dogs", "trip:saved"])
                apply(current, libraryIsSettled: true, cacheContentIsSettled: true)
                await scheduler.settleForTesting()
                try #require(scheduler.discovery.hasComputed)
                #expect(shown(current).contains("concept:dogs"), "a pass without visual stages keeps saved concepts")
                #expect(
                    !shown(current).contains("trip:saved"), "the metadata that the pass computed replaces saved trips")
            case .completeResult:
                let off = MLSearchFirstPaintState(isEnabled: false, selectedModelID: nil, activatedRevision: nil)
                let offStore = FirstPaintStore(
                    try SmartSearchFirstPaint.make(from: saved, state: off).encoded(), state: off)
                func applyOff(libraryIsSettled: Bool) {
                    scheduler.update(
                        sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                        timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                        indexedAssetCount: { 0 }, searchEvidence: nil, libraryIsSettled: libraryIsSettled,
                        cacheContentIsSettled: libraryIsSettled, firstPaintIsSettled: true,
                        firstPaintAccess: { await offStore.access(readsRecord: $0) })
                }
                applyOff(libraryIsSettled: false)
                await scheduler.settleForTesting()
                try #require(shown(.disabled).contains("trip:saved"))
                applyOff(libraryIsSettled: true)
                await scheduler.settleForTesting()
                try #require(scheduler.discovery.lastRefreshCompleted)
                #expect(scheduler.discovery.firstPaint == nil, "a complete result replaces every saved row")
                #expect(!shown(.disabled).contains("trip:saved"))
            }
        }

        /// An input that arrives while the lease of the rows on screen is checked is checked again: the answer of the
        /// first check can be older than that input.
        @Test func aCheckThatAnInputInterruptedChecksAgain() async throws {
            let items = SmartSearchPreviewWarmTests.summerItems
            let row = TimelineSearchSuggestion(
                id: "a", query: "a", title: "a", subtitle: nil, systemImage: "photo", kind: .trip,
                matchingUIDs: [items[0].uid], representativeUIDs: [items[0].uid])
            let saved = SmartSearchDiscoveryModel.PersistedSnapshot(
                candidates: [row], forYouIDs: ["a"], chipIDs: [], showsSmartSearchHint: false, visualAvailability: nil,
                visualCompletedWhenReady: false, placeNames: [:], placeNamesLocale: "x")
            let store = FirstPaintStore(
                try SmartSearchFirstPaint.make(from: saved, state: Self.offState).encoded(), state: Self.offState)
            let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
                _, _ in
                nil
            }
            defer { scheduler.reset() }
            func apply(revision: UInt64) {
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                    timelineRevision: revision, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                    indexedAssetCount: { 0 }, searchEvidence: nil, libraryIsSettled: false,
                    cacheContentIsSettled: false,
                    firstPaintIsSettled: true, firstPaintAccess: { await store.access(readsRecord: $0) })
            }
            apply(revision: 1)
            await scheduler.waitForFirstPaintForTesting()
            try #require(scheduler.discovery.firstPaint != nil)
            await store.runDuringNextCheck {
                await store.retire()
                apply(revision: 3)
            }
            apply(revision: 2)
            await scheduler.waitForFirstPaintForTesting()
            #expect(scheduler.discovery.firstPaint == nil, "the input that arrived during the check is checked")
        }

        enum SavedRowsLeave: String, CaseIterable {
            case photoDeleted, photoMissingAtLaunch, photoDeletedDuringRead, scopeLost, scopeLostDuringRead
            case searchStateChanged, searchStateChangedDuringRead, accountReset, leaseRetiredDuringRead
            case leaseEndedWhileShown
        }

        /// Saved rows never show a photo that left the library, and leave with the scope, the search state, the lease
        /// or the account. A removal that an input reports takes effect in the same call. An input that arrives during
        /// a read is read again.
        @Test(arguments: SavedRowsLeave.allCases) func savedRowsLeaveWithTheirPhotoScopeOrAccount(
            _ change: SavedRowsLeave
        ) async throws {
            let items = (0..<8).map {
                PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
            }
            func row(_ id: String, _ previews: [PhotoUID]) -> TimelineSearchSuggestion {
                TimelineSearchSuggestion(
                    id: id, query: id, title: id, subtitle: nil, systemImage: "photo", kind: .trip,
                    matchingUIDs: Set(previews), representativeUIDs: previews)
            }
            let saved = SmartSearchDiscoveryModel.PersistedSnapshot(
                candidates: [row("a", [items[0].uid, items[1].uid]), row("b", [items[2].uid])], forYouIDs: ["a", "b"],
                chipIDs: [], showsSmartSearchHint: true, visualAvailability: nil, visualCompletedWhenReady: false,
                placeNames: [:], placeNamesLocale: "x")
            let visual = visualSnapshot(settled: 8, ready: true)
            let state = change == .searchStateChangedDuringRead ? Self.visualState : Self.offState
            let store = FirstPaintStore(
                try SmartSearchFirstPaint.make(from: saved, state: state).encoded(), state: state,
                current: change != .leaseRetiredDuringRead)
            let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
                _, _ in
                nil
            }
            defer { scheduler.reset() }
            func apply(
                _ library: [PhotoItem], revision: UInt64, snapshot: MLSmartSearchSnapshot = .disabled,
                settled: Bool = true, from source: FirstPaintStore? = nil
            ) {
                let source = source ?? store
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: library)],
                    timelineRevision: revision, favoriteUIDs: [], coordinates: [], snapshot: snapshot,
                    indexedAssetCount: { 0 }, searchEvidence: nil, libraryIsSettled: false,
                    cacheContentIsSettled: false,
                    firstPaintIsSettled: settled, firstPaintAccess: { await source.access(readsRecord: $0) })
            }
            func shown(_ snapshot: MLSmartSearchSnapshot = .disabled) -> [String] {
                scheduler.discovery.forYou(
                    content: SmartSearchContentIdentity(timelineRevision: 0, favoriteUIDs: []), snapshot: snapshot
                ).map(\.id)
            }
            let withoutB = items.filter { $0.uid != items[2].uid }
            switch change {
            case .photoMissingAtLaunch:
                apply(withoutB, revision: 1)
                await scheduler.waitForFirstPaintForTesting()
                #expect(shown() == ["a"], "a row whose preview the library lacks is not shown")
                return
            case .photoDeletedDuringRead, .scopeLostDuringRead, .searchStateChangedDuringRead:
                // The controller reports Smart Search off until the lifecycle has started.
                apply(items, revision: 1)
                switch change {
                case .photoDeletedDuringRead: apply(withoutB, revision: 2)
                case .scopeLostDuringRead: apply(items, revision: 1, settled: false)
                default: apply(items, revision: 1, snapshot: visual)
                }
                await scheduler.waitForFirstPaintForTesting()
                switch change {
                case .photoDeletedDuringRead: #expect(shown() == ["a"])
                case .scopeLostDuringRead: #expect(shown().isEmpty)
                default: #expect(shown(visual) == ["a", "b"], "the input during the read is read again")
                }
                return
            case .accountReset:
                // Another account has no saved rows. The read of the earlier account must not show its rows.
                apply(items, revision: 1)
                scheduler.reset()
                apply(items, revision: 1, from: FirstPaintStore())
                await scheduler.waitForFirstPaintForTesting()
                #expect(shown().isEmpty, "a read that a reset retired never shows its rows")
                return
            case .leaseRetiredDuringRead:
                apply(items, revision: 1)
                await scheduler.waitForFirstPaintForTesting()
                #expect(shown().isEmpty, "a read whose lease ended shows nothing")
                return
            default:
                break
            }
            apply(items, revision: 1)
            await scheduler.waitForFirstPaintForTesting()
            try #require(shown() == ["a", "b"])
            switch change {
            case .photoDeleted:
                apply(withoutB, revision: 2)
                #expect(shown() == ["a"])
            case .scopeLost:
                apply(items, revision: 1, settled: false)
                #expect(shown().isEmpty)
                #expect(scheduler.discovery.firstPaint == nil)
            case .searchStateChanged:
                apply(items, revision: 1, snapshot: visual)
                #expect(shown(visual).isEmpty)
                #expect(scheduler.discovery.firstPaint == nil)
            case .leaseEndedWhileShown:
                // A new model revision ends the lease of the rows on screen; the next input withdraws them.
                await store.retire()
                apply(items, revision: 2)
                await scheduler.waitForFirstPaintForTesting()
                #expect(shown().isEmpty)
            default:
                Issue.record("unhandled case \(change)")
            }
        }
    #endif

    @Test func indexProgressDoesNotRearmAnExhaustedPersistenceWrite() async throws {
        let cache = SnapshotCache()
        await cache.failNextSave(count: 100)
        let probe = EvidenceProbe()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let scheduler = SmartSearchDiscoveryScheduler(
            runtimeState: LibraryRuntimeState(), debounce: .zero, retryDelays: Self.shortRetryDelays
        ) { _, _ in nil }
        defer { scheduler.reset() }
        func apply(_ snapshot: MLSmartSearchSnapshot) {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                timelineRevision: 1, favoriteUIDs: Set(items.map(\.uid)), coordinates: [],
                snapshot: snapshot, indexedAssetCount: { 8 },
                searchEvidence: { await probe.query(sensitive: items[0].uid) },
                cacheAccess: { await cache.access() })
        }
        // The visual index stays complete, so the content and the cache key stay equal; only the scheduler key
        // changes while index work runs, and the update gets past its early return.
        func indexing() -> MLSmartSearchSnapshot {
            let complete = visualSnapshot(settled: 8, ready: true)
            let progress = MLSmartSearchAggregateProgress(
                totalWorkUnits: 100, settledWorkUnits: 20, permanentlyUnavailableAssets: 0)
            return MLSmartSearchSnapshot(
                isEnabled: true, selectedModelID: complete.selectedModelID, phase: complete.phase,
                installedModelBytes: 0, availableModels: [], isSearchAvailable: true,
                indexingState: .waiting(progress))
        }
        apply(visualSnapshot(settled: 8, ready: true))
        for _ in 0..<2_000 where await cache.saves < 4 || scheduler.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await cache.saves == 4)
        for _ in 0..<2 {
            apply(indexing())
            apply(visualSnapshot(settled: 8, ready: true))
            #if DEBUG
                await scheduler.waitForRefreshForTesting()
            #endif
        }
        #expect(await cache.saves == 4, "index progress must not renew an exhausted disk-write budget")
        #expect(await probe.calls == 1)
        #expect(scheduler.discovery.hasComputed, "failed persistence must retain usable rows")
    }

    @Test func relaunchRetriesCacheWhenModelStartupFinishesBeforeCoverageRestores() async throws {
        let probe = EvidenceProbe()
        let cache = SnapshotCache()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let sections = [TimelineSection(id: "all", date: Date(), title: "", items: items)]
        let ready = visualSnapshot(settled: 8, ready: true)
        func apply(_ scheduler: SmartSearchDiscoveryScheduler, phase: MLSmartSearchPhase, cacheReady: Bool) {
            let snapshot = MLSmartSearchSnapshot(
                isEnabled: ready.isEnabled,
                selectedModelID: ready.selectedModelID, phase: phase,
                installedModelBytes: ready.installedModelBytes, availableModels: ready.availableModels,
                isSearchAvailable: false, indexingState: cacheReady ? ready.indexingState : .idle)
            scheduler.update(
                sections: sections, timelineRevision: 1, favoriteUIDs: Set(items.map(\.uid)), coordinates: [],
                snapshot: snapshot, indexedAssetCount: { cacheReady ? 8 : 0 },
                searchEvidence: { await probe.query(sensitive: items[0].uid) },
                cacheAccess: { cacheReady ? await cache.access() : nil })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        apply(first, phase: ready.phase, cacheReady: true)
        for _ in 0..<200 where await cache.data == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await cache.data != nil)
        let expected = first.discovery.forYou
        try #require(expected.contains { !$0.representativeUIDs.isEmpty })
        first.reset()

        let runtime = LibraryRuntimeState()
        let search = runtime.beginActivity(.search)
        defer { search.end() }
        let next = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { next.reset() }
        apply(next, phase: .preparingModel, cacheReady: false)
        try await Task.sleep(for: .milliseconds(25))
        #expect(!next.discovery.hasComputed)
        apply(next, phase: .waiting(.init(total: 0, indexed: 0, permanentlyUnindexable: 0)), cacheReady: true)
        for _ in 0..<200 where !next.discovery.hasComputed {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(next.discovery.forYou == expected, "saved suggestions must not wait for a new coverage pass")
        #expect(await probe.calls == 1, "restoring completed rows must not rerun their evidence scan")
    }

    @Test(arguments: ["unstableContent", "favorites", "missingGate"])
    func relaunchDoesNotPresentProvisionalOrChangedContentAsCurrent(
        change: String
    ) async throws {
        let probe = EvidenceProbe()
        let cache = SnapshotCache()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let sections = [TimelineSection(id: "all", date: Date(), title: "", items: items)]
        func apply(_ scheduler: SmartSearchDiscoveryScheduler, favorites: Set<PhotoUID>, settled: Bool) {
            scheduler.update(
                sections: sections, timelineRevision: 1, favoriteUIDs: favorites, coordinates: [],
                snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
                searchEvidence: { await probe.query(sensitive: items[0].uid) },
                cacheContentIsSettled: settled,
                cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in nil }
        apply(first, favorites: Set(items.map(\.uid)), settled: true)
        for _ in 0..<200 where !first.discovery.lastRefreshCompleted || first.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(first.discovery.lastRefreshCompleted)
        first.reset()
        let runtime = LibraryRuntimeState()
        runtime.update { $0.activeSearchCount = 1 }
        let next = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { next.reset() }
        let favorites = Set((change == "favorites" ? Array(items.dropFirst()) : items).map(\.uid))
        if change == "missingGate" {
            let data = try #require(await cache.data)
            let saved = try PropertyListDecoder().decode(SmartSearchDiscoveryPersistence.self, from: data)
            let evidence = try #require(saved.evidence)
            let invalid = SmartSearchDiscoveryPersistence(
                version: saved.version, modelKey: saved.modelKey, fingerprint: saved.fingerprint,
                snapshot: saved.snapshot,
                evidence: MLSearchBatchResults(
                    results: Array(evidence.results.dropFirst()), scannedUIDs: evidence.scannedUIDs))
            await cache.save(try invalid.encoded())
        }
        apply(next, favorites: favorites, settled: change != "unstableContent")
        try await Task.sleep(for: .milliseconds(50))
        #expect(!next.discovery.hasComputed, "unstable or different content must not become a current saved snapshot")
        runtime.update { $0.activeSearchCount = 0 }
        apply(next, favorites: favorites, settled: true)
        for _ in 0..<200 where !next.discovery.lastRefreshCompleted || next.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(next.discovery.lastRefreshCompleted)
        #expect(next.discovery.computedContent?.favoriteCount == favorites.count)
        #expect(await probe.calls == (change == "missingGate" ? 2 : 1))
    }

    @Test func metadataChangeAfterRelaunchReusesVisualEvidenceAndResolvedPlaces() async throws {
        let probe = EvidenceProbe()
        let cache = SnapshotCache()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let sections = [TimelineSection(id: "all", date: Date(), title: "", items: items)]
        let coordinates = items.map {
            PhotoCoordinate(uid: $0.uid, latitude: 48.2, longitude: 16.3, date: $0.captureTime)
        }
        func apply(_ scheduler: SmartSearchDiscoveryScheduler, favorites: Set<PhotoUID>, revision: UInt64) {
            scheduler.update(
                sections: sections, timelineRevision: revision, favoriteUIDs: favorites, coordinates: coordinates,
                snapshot: visualSnapshot(settled: 8, ready: true), indexedAssetCount: { 8 },
                searchEvidence: { await probe.query(sensitive: items[0].uid) }, cacheAccess: { await cache.access() })
        }
        let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            await probe.placeName()
        }
        apply(first, favorites: Set(items.map(\.uid)), revision: 20)
        for _ in 0..<200 where !first.discovery.lastRefreshCompleted || first.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(first.discovery.lastRefreshCompleted)
        try #require(await probe.placeCalls == 1)
        first.reset()
        let second = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            await probe.placeName()
        }
        defer { second.reset() }
        apply(second, favorites: Set(items.dropFirst().map(\.uid)), revision: 1)
        for _ in 0..<200 where !second.discovery.lastRefreshCompleted || second.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(second.discovery.computedContent?.favoriteCount == 7)
        #expect(await probe.calls == 1, "metadata changes must reuse saved evidence")
        #expect(await probe.placeCalls == 1, "unchanged place cells must not request their names again after relaunch")
    }

    #if DEBUG
        private struct UnusedTransport: MLModelArtifactTransport {
            func download(
                from url: URL, to destination: URL, expectedByteCount: Int64,
                progress: @escaping @Sendable (Int64, Int64?) async -> Void
            ) async throws {
                throw URLError(.fileDoesNotExist)
            }
        }

        private struct NoStores: MLIndexStoreProvider {
            func openStore() -> (any MLIndexStore)? { nil }
            func closeStore() {}
        }

        private struct NoRuntime: MLSmartSearchRuntimeProvider {
            func makeSession(
                model: MLInstalledModel, store: any MLIndexStore, shouldContinueIndexing: @escaping @Sendable () -> Bool
            ) async throws -> any MLSmartSearchSession {
                throw URLError(.cancelled)
            }
        }

        /// A controller that has no model and never indexes: the scheduler only compares its identity.
        @MainActor private static func makeController(
            featureAvailability: AppFeatureAvailability = .available
        ) throws -> MLSmartSearchController {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "scheduler-controller-\(UUID().uuidString)", isDirectory: true)
            let layout = MLModelInstallLayout(rootDirectory: root)
            return MLSmartSearchController(
                lifecycle: MLSmartSearchLifecycle(
                    dependencies: .init(
                        catalog: .init(entries: []), layout: layout,
                        stateStore: FileMLSmartSearchStateStore(layout: layout),
                        installer: MLModelInstaller(layout: layout, transport: UnusedTransport()),
                        storeProvider: NoStores(), runtimeProvider: NoRuntime(), assetsProvider: { .authoritative([]) },
                        governor: MLAlwaysPermitsIndexing(), allowsDeveloperModels: false,
                        featureAvailability: featureAvailability)))
        }

        @Test func aRestrictedSmartSearchCostsOnePassAndKeepsTheLibraryRows() async throws {
            let controller = try Self.makeController(featureAvailability: .restricted(.updateRequired))
            for await restriction in Observations({ controller.snapshot.restriction }) {
                guard let restriction else { continue }
                let store = FeatureUpdate()
                await store.prepare {
                    #expect(store.url(for: restriction) == nil)
                    return .production
                }
                await store.prepare { throw URLError(.notConnectedToInternet) }
                #expect(store.url(for: restriction)?.absoluteString == "https://apps.apple.com/app/id6805117080")
                #expect(store.url(for: .paused) == nil)
                let sandbox = FeatureUpdate()
                await sandbox.prepare { .sandbox }
                #expect(sandbox.url(for: restriction) == nil)
                let development = FeatureUpdate()
                await development.prepare { .xcode }
                #expect(development.url(for: restriction) == nil)
                let offline = FeatureUpdate()
                await offline.prepare { throw URLError(.notConnectedToInternet) }
                await offline.prepare { .production }
                #expect(offline.url(for: restriction) == nil)
                break
            }
            let scheduler = SmartSearchDiscoveryScheduler(
                runtimeState: LibraryRuntimeState(), debounce: .zero, retryDelays: Self.shortRetryDelays
            ) { _, _ in nil }
            defer { scheduler.reset() }
            scheduler.update(
                sections: [
                    TimelineSection(id: "all", date: Date(), title: "", items: SmartSearchPreviewWarmTests.summerItems)
                ], timelineRevision: 1, favoriteUIDs: [], coordinates: [], smartSearch: controller)
            await scheduler.settleForTesting()
            #expect(scheduler.discovery.forYou.contains { $0.kind == .season })
            #expect(scheduler.metadataPassCount == 1)
        }

        private actor PreviewWarmProbe {
            struct Call {
                let uids: [PhotoUID]
                /// The previews of the rows that were on screen when the warm-up started.
                let shown: Set<PhotoUID>
            }
            var calls: [Call] = []
            func record(_ uids: [PhotoUID], shown: Set<PhotoUID>) { calls.append(Call(uids: uids, shown: shown)) }
            func clear() { calls = [] }
        }

        /// The rows on screen: the saved rows of a cold start are not part of the raw rows.
        @MainActor private static func onScreen(
            _ scheduler: SmartSearchDiscoveryScheduler, savedRows: Bool
        ) -> [TimelineSearchSuggestion] {
            savedRows
                ? scheduler.discovery.forYou(
                    content: SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: []), snapshot: .disabled)
                : scheduler.discovery.forYou
        }

        /// The previews of the first six rows with two previews each, in order and once each: what a landing shows on
        /// its first screen.
        private static func firstScreenPreviews(of rows: [TimelineSearchSuggestion]) -> [PhotoUID] {
            var previews: [PhotoUID] = []
            for row in rows.prefix(6) {
                for uid in row.representativeUIDs.prefix(2) where !previews.contains(uid) { previews.append(uid) }
            }
            return previews
        }

        enum WarmedRows: String, CaseIterable { case metadata, concepts, places, relaunch, firstPaint }

        /// Every row set goes on screen with its previews decoded from the cache: each preview of the first screen was
        /// warmed while it was not shown yet, for rows of each step, for the rows that a relaunch restores and for the
        /// saved rows of a cold start.
        @Test(arguments: WarmedRows.allCases) func previewsAreDecodedBeforeTheirRowsShow(
            _ rows: WarmedRows
        ) async throws {
            let probe = EvidenceProbe()
            let cache = SnapshotCache()
            let store = FirstPaintStore()
            let warm = PreviewWarmProbe()
            let paints = rows == .firstPaint
            // One photo on each of 24 days of a past summer gives metadata rows. The concept rows and the place rows
            // use other photos than those that the season row shows.
            let items = SmartSearchPreviewWarmTests.summerItems
            let sections = [TimelineSection(id: "all", date: Date(), title: "", items: items)]
            let visual = rows != .metadata && !paints
            let conceptUIDs = rows == .places ? [] : Array(items.prefix(12).map(\.uid))
            let coordinates =
                rows == .concepts
                ? []
                : items.suffix(6).map {
                    PhotoCoordinate(uid: $0.uid, latitude: 48.2, longitude: 16.3, date: $0.captureTime)
                }
            let sensitive = items[10].uid
            @Sendable func evidence() async -> MLSearchBatchResults {
                await probe.query(
                    sensitive: sensitive, conceptUIDs: conceptUIDs, scanned: Set(items.map(\.uid)))
            }
            func apply(_ scheduler: SmartSearchDiscoveryScheduler, coldStart: Bool = false) {
                // A cold start has the saved rows and the library, but neither the favorites nor the full restore.
                var firstPaintAccess: (@Sendable (_ readsRecord: Bool) async -> MLSearchFirstPaintAccess?)?
                if paints { firstPaintAccess = { await store.access(readsRecord: $0) } }
                scheduler.update(
                    sections: sections, timelineRevision: 1, favoriteUIDs: [], coordinates: coordinates,
                    snapshot: visual ? visualSnapshot(settled: 8, ready: true) : .disabled,
                    indexedAssetCount: { visual ? 8 : 0 },
                    searchEvidence: visual ? { @Sendable in await evidence() } : nil,
                    libraryIsSettled: !coldStart, cacheContentIsSettled: !coldStart, firstPaintIsSettled: paints,
                    cacheAccess: { await cache.access() }, firstPaintAccess: firstPaintAccess,
                    previewWarmer: { uids in
                        let shown = await MainActor.run {
                            Set(Self.firstScreenPreviews(of: Self.onScreen(scheduler, savedRows: paints)))
                        }
                        await warm.record(uids, shown: shown)
                    })
            }
            func expectWarmedBeforeShown(_ scheduler: SmartSearchDiscoveryScheduler) async {
                let expected = Self.firstScreenPreviews(of: Self.onScreen(scheduler, savedRows: paints))
                #expect(!expected.isEmpty)
                let calls = await warm.calls
                for uid in expected {
                    #expect(calls.contains { $0.uids.contains(uid) && !$0.shown.contains(uid) }, "\(uid.nodeID)")
                }
            }
            let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
                await probe.placeName()
            }
            apply(first)
            await first.settleForTesting()
            try #require(first.discovery.lastRefreshCompleted)
            switch rows {
            case .metadata: try #require(first.discovery.forYou.contains { $0.kind == .season })
            case .concepts: try #require(first.discovery.forYou.contains { $0.kind == .concept })
            case .places: try #require(first.discovery.forYou.contains { $0.kind == .place })
            case .relaunch: try #require(first.discovery.forYou.contains { $0.kind == .concept })
            case .firstPaint:
                try #require(first.discovery.forYou.contains { $0.kind == .season })
                try #require(await store.saves == 1, "the completed rows were saved")
            }
            if rows != .relaunch && rows != .firstPaint {
                await expectWarmedBeforeShown(first)
                first.reset()
                return
            }
            first.reset()
            await warm.clear()
            if paints {
                let coldStart = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
                    _, _ in nil
                }
                defer { coldStart.reset() }
                apply(coldStart, coldStart: true)
                await coldStart.settleForTesting()
                try #require(coldStart.discovery.firstPaint != nil)
                try #require(!coldStart.discovery.hasComputed)
                await expectWarmedBeforeShown(coldStart)
                return
            }
            let runtime = LibraryRuntimeState()
            runtime.update { $0.activeSearchCount = 1 }
            let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { relaunched.reset() }
            apply(relaunched)
            await relaunched.settleForTesting()
            try #require(relaunched.discovery.hasComputed)
            await expectWarmedBeforeShown(relaunched)
        }

        /// A restore that does not show its rows decodes nothing, and a later restore does not decode again.
        @Test func aRestoreThatIsSkippedDecodesNothing() async throws {
            let cache = SnapshotCache()
            let warm = PreviewWarmProbe()
            let items = SmartSearchPreviewWarmTests.summerItems
            func apply(
                _ scheduler: SmartSearchDiscoveryScheduler, library: [PhotoItem], revision: UInt64,
                decoding: Bool = true
            ) {
                var warmer: SmartSearchDiscoveryModel.PreviewWarmer?
                if decoding { warmer = { @Sendable uids in await warm.record(uids, shown: []) } }
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: library)],
                    timelineRevision: revision, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                    indexedAssetCount: { 0 }, searchEvidence: nil, cacheAccess: { await cache.access() },
                    previewWarmer: warmer)
            }
            let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
                nil
            }
            apply(first, library: items, revision: 1)
            await first.settleForTesting()
            first.reset()
            await warm.clear()
            let runtime = LibraryRuntimeState()
            runtime.update { $0.activeSearchCount = 1 }
            let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { relaunched.reset() }
            apply(relaunched, library: items, revision: 1)
            await relaunched.settleForTesting()
            try #require(relaunched.discovery.hasComputed)
            let restored = await warm.calls.count
            try #require(restored == 1)
            let added = PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "new"), captureTime: Date(), mediaType: "image/jpeg")
            let changed = items + [added]
            apply(relaunched, library: changed, revision: 2)
            await relaunched.settleForTesting()
            #expect(
                await warm.calls.count == restored, "a restore of an older result into rows that show decodes nothing")

            // No preview was decoded before in this scheduler: rows that show still keep an older restore from decoding.
            let searching = LibraryRuntimeState()
            let computing = SmartSearchDiscoveryScheduler(runtimeState: searching, debounce: .zero) { _, _ in nil }
            defer { computing.reset() }
            apply(computing, library: items, revision: 1, decoding: false)
            await computing.settleForTesting()
            try #require(computing.discovery.hasComputed)
            // A search in progress blocks the refresh, so only the restore of the older result can decode.
            searching.update { $0.activeSearchCount = 1 }
            apply(computing, library: changed, revision: 2)
            await computing.settleForTesting()
            #expect(await warm.calls.count == restored, "rows that show decode nothing for an older restore")
        }

        /// The account that left during the decode of a restore shows nothing: the restore checks again after the wait.
        @Test func aRestoreThatTheAccountLeftDuringTheDecodeShowsNothing() async throws {
            let cache = SnapshotCache()
            let items = SmartSearchPreviewWarmTests.summerItems
            func apply(_ scheduler: SmartSearchDiscoveryScheduler, warmer: SmartSearchDiscoveryModel.PreviewWarmer?) {
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                    timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                    indexedAssetCount: { 0 }, searchEvidence: nil, cacheAccess: { await cache.access() },
                    previewWarmer: warmer)
            }
            let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
                nil
            }
            apply(first, warmer: nil)
            await first.settleForTesting()
            first.reset()
            let runtime = LibraryRuntimeState()
            runtime.update { $0.activeSearchCount = 1 }
            let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { relaunched.reset() }
            let warm = PreviewWarmProbe()
            apply(relaunched) { uids in
                await warm.record(uids, shown: [])
                await MainActor.run { relaunched.reset() }
            }
            await relaunched.settleForTesting()
            try #require(await warm.calls.count == 1, "the restore reached the decode")
            #expect(
                !relaunched.discovery.hasComputed, "a restore that the reset overtook during the decode shows nothing")
        }

        /// The lease of the restore that ended during the decode: the restore reads the cache again instead of showing
        /// the rows of the retired read.
        @Test func aRestoreWhoseLeaseEndedDuringTheDecodeShowsNothingOfTheRetiredRead() async throws {
            let cache = SnapshotCache()
            let items = SmartSearchPreviewWarmTests.summerItems
            func apply(_ scheduler: SmartSearchDiscoveryScheduler, warmer: SmartSearchDiscoveryModel.PreviewWarmer?) {
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                    timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                    indexedAssetCount: { 0 }, searchEvidence: nil, cacheAccess: { await cache.access() },
                    previewWarmer: warmer)
            }
            let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
                nil
            }
            apply(first, warmer: nil)
            await first.settleForTesting()
            first.reset()
            let runtime = LibraryRuntimeState()
            runtime.update { $0.activeSearchCount = 1 }
            let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { relaunched.reset() }
            let reads = await cache.reads
            apply(relaunched) { _ in await cache.endLeases() }
            await relaunched.settleForTesting()
            #expect(await cache.reads == reads + 2, "the restore read again after its lease ended")
            #expect(!relaunched.discovery.hasComputed, "rows of a retired read do not show")
        }

        /// The call that changes the Smart Search controller resets the scheduler. The thumbnail source of that call
        /// survives the reset, so the restore of the cold start decodes its previews.
        @Test func aControllerThatChangesBetweenTwoUpdatesKeepsTheThumbnailSource() async throws {
            let cache = SnapshotCache()
            let items = SmartSearchPreviewWarmTests.summerItems
            let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
                nil
            }
            first.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                indexedAssetCount: { 0 }, searchEvidence: nil, cacheAccess: { await cache.access() })
            await first.settleForTesting()
            first.reset()

            let runtime = LibraryRuntimeState()
            runtime.update { $0.activeSearchCount = 1 }
            let relaunched = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { relaunched.reset() }
            let warm = PreviewWarmProbe()
            let controller = try Self.makeController()
            defer { Task { await controller.lifecycleActor.shutdown() } }
            func apply(_ smartSearch: MLSmartSearchController?) {
                relaunched.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                    timelineRevision: 1, favoriteUIDs: [], coordinates: [], smartSearch: smartSearch,
                    snapshot: .disabled, indexedAssetCount: { 0 }, searchEvidence: nil,
                    cacheAccess: { await cache.access() },
                    previewWarmer: { await warm.record($0, shown: []) })
            }
            // The cold start has no controller yet; it arrives with the next call.
            apply(nil)
            await relaunched.settleForTesting()
            await warm.clear()
            apply(controller)
            await relaunched.settleForTesting()
            #expect(await warm.calls.isEmpty == false, "the call that changed the controller decodes the previews")
        }

        enum LeavesDuringTheDecode: String, CaseIterable { case searchState, scope, photo, reset }

        /// Saved rows wait for the decode of their previews, and the checks that let them show run again after the
        /// wait: rows of a search state that ended, rows of an account scope that closed, rows of a photo that left and rows of a scheduler that was reset do not
        /// show. A scope that closed lets the next input read the record again.
        @Test(arguments: LeavesDuringTheDecode.allCases) func savedRowsThatLeaveDuringTheDecodeDoNotShow(
            _ leaving: LeavesDuringTheDecode
        ) async throws {
            let cache = SnapshotCache()
            let store = FirstPaintStore()
            let items = SmartSearchPreviewWarmTests.summerItems
            func apply(
                _ scheduler: SmartSearchDiscoveryScheduler, library: [PhotoItem], revision: UInt64,
                coldStart: Bool, warmer: SmartSearchDiscoveryModel.PreviewWarmer?
            ) {
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: library)],
                    timelineRevision: revision, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                    indexedAssetCount: { 0 }, searchEvidence: nil, libraryIsSettled: !coldStart,
                    cacheContentIsSettled: !coldStart, firstPaintIsSettled: true,
                    cacheAccess: { await cache.access() }, firstPaintAccess: { await store.access(readsRecord: $0) },
                    previewWarmer: warmer)
            }
            let first = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
                nil
            }
            apply(first, library: items, revision: 1, coldStart: false, warmer: nil)
            await first.settleForTesting()
            try #require(await store.saves == 1)
            first.reset()

            let coldStart = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) {
                _, _ in nil
            }
            defer { coldStart.reset() }
            let warm = PreviewWarmProbe()
            apply(coldStart, library: items, revision: 1, coldStart: true) { uids in
                await warm.record(uids, shown: [])
                switch leaving {
                case .searchState: await store.changeState(to: Self.visualState)
                case .reset:
                    // The new input has no way to read the record, so only the old read could show rows.
                    await MainActor.run {
                        coldStart.reset()
                        coldStart.update(
                            sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                            timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                            indexedAssetCount: { 0 }, searchEvidence: nil, libraryIsSettled: false,
                            cacheContentIsSettled: false, firstPaintIsSettled: true)
                    }
                case .scope, .photo:
                    let scopeCloses = leaving == .scope
                    let remaining = scopeCloses ? items : items.filter { $0.uid != uids[0] }
                    await MainActor.run {
                        coldStart.update(
                            sections: [TimelineSection(id: "all", date: Date(), title: "", items: remaining)],
                            timelineRevision: scopeCloses ? 1 : 2, favoriteUIDs: [], coordinates: [],
                            snapshot: .disabled, indexedAssetCount: { 0 }, searchEvidence: nil,
                            libraryIsSettled: false, cacheContentIsSettled: false, firstPaintIsSettled: !scopeCloses,
                            cacheAccess: { await cache.access() },
                            firstPaintAccess: { await store.access(readsRecord: $0) })
                    }
                }
            }
            await coldStart.settleForTesting()
            let removed = try #require(await warm.calls.first?.uids.first, "the saved rows reached the decode")
            #expect(!coldStart.discovery.hasComputed)
            switch leaving {
            case .searchState, .scope, .reset: #expect(coldStart.discovery.firstPaint == nil)
            case .photo: #expect(coldStart.discovery.firstPaint?.previewUIDs.contains(removed) != true)
            }
            if leaving == .scope {
                apply(coldStart, library: items, revision: 1, coldStart: true, warmer: nil)
                await coldStart.settleForTesting()
                #expect(coldStart.discovery.firstPaint != nil, "the record is read again when the scope opens again")
            }
        }

        /// A publish waits for the previews no longer than the timeout: the rows show although a decode does not end.
        @Test func aSlowWarmDoesNotHoldTheRows() async throws {
            let scheduler = SmartSearchDiscoveryScheduler(
                runtimeState: LibraryRuntimeState(), debounce: .zero
            ) { _, _ in nil }
            defer { scheduler.reset() }
            let (stalled, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let (events, report) = AsyncStream<Bool>.makeStream()
            let (started, markStarted) = AsyncStream<Void>.makeStream()
            let origin = Duration.seconds(100)
            scheduler.previewWarmNowForTesting = { origin }
            scheduler.waitForPreviewWarmTimeoutForTesting = { deadline in
                #expect(deadline == origin + .milliseconds(300))
                for await _ in started {}
            }
            let decode = Task { for await _ in stalled {} }
            scheduler.update(
                sections: [
                    TimelineSection(id: "all", date: Date(), title: "", items: SmartSearchPreviewWarmTests.summerItems)
                ],
                timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled, indexedAssetCount: { 0 },
                searchEvidence: nil,
                previewWarmer: { _ in
                    markStarted.finish()
                    // Like a queued decode, this work stays held even after the caller is cancelled.
                    await withTaskCancellationHandler {
                        await decode.value
                    } onCancel: {
                        report.yield(false)
                    }
                })
            let publish = Task {
                await scheduler.settleForTesting()
                report.yield(true)
            }
            var outcomes = events.makeAsyncIterator()
            #expect(await outcomes.next() == true, "the rows must publish while the decode is still held")
            #expect(scheduler.discovery.hasComputed)
            release.finish()
            _ = await publish.value
        }
    #endif

    @Test func aSavedTripResolvesWhileSearchBlocksAutomaticRefresh() async throws {
        let runtime = LibraryRuntimeState()
        runtime.update { $0.activeSearchCount = 1 }
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { scheduler.reset() }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let items = (0..<37).map { index in
            PhotoItem(
                uid: PhotoUID(volumeID: "test", nodeID: "trip-\(index)"),
                captureTime: date.addingTimeInterval(Double(max(0, index - 29)) * 86400),
                mediaType: "image/jpeg")
        }
        let sections = [TimelineSection(id: "library", date: date, title: "", items: items)]
        let source = SmartSearchDiscoveryModel { _, _ in nil }
        await source.refresh(
            sections: sections, timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
            indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: false, metadataOnly: true)
        let shown = try #require(
            source.resolvableSuggestions(
                content: SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: []), snapshot: .disabled
            ).first { $0.kind == .trip })
        let saved = TimelineSearchSuggestion(
            id: shown.id, query: shown.query, title: shown.title, subtitle: shown.subtitle,
            systemImage: shown.systemImage, kind: .trip, matchingUIDs: nil,
            representativeUIDs: shown.representativeUIDs)
        let removed = try #require(shown.matchingUIDs?.subtracting(shown.representativeUIDs).first)
        let current = [TimelineSection(id: "library", date: date, title: "", items: items.filter { $0.uid != removed })]
        scheduler.update(
            sections: current, timelineRevision: 2, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
            indexedAssetCount: { 0 }, searchEvidence: nil)
        let choice = scheduler.beginSavedSelection(saved)
        let request = try #require(
            scheduler.savedSelectionRequest(
                choice, text: saved.query, content: SmartSearchContentIdentity(timelineRevision: 2, favoriteUIDs: []),
                snapshot: .disabled, scope: .all))
        guard case .resolved(let resolved) = await scheduler.resolveSavedSelection(request) else {
            Issue.record("a foreground selection must resolve before automatic refresh")
            return
        }
        #expect(resolved.id == saved.id)
        #expect(resolved.matchingUIDs == shown.matchingUIDs?.subtracting([removed]))
        #expect(!scheduler.discovery.hasComputed)

        let content = SmartSearchContentIdentity(timelineRevision: 2, favoriteUIDs: [])
        let edited = try #require(
            scheduler.savedSelectionRequest(
                choice, text: "another query", content: content, snapshot: .disabled, scope: .all))
        #expect(await scheduler.resolveSavedSelection(edited) == .ended)
        let narrowed = try #require(
            scheduler.savedSelectionRequest(
                choice, text: saved.query, content: content, snapshot: .disabled, scope: .text))
        #expect(await scheduler.resolveSavedSelection(narrowed) == .ended)
        scheduler.reset()
        #expect(await scheduler.resolveSavedSelection(request) == .ended)
    }

    private func tripSections(_ prefix: String, busyDayCount: Int) -> [TimelineSection] {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let items = (0..<(busyDayCount + 7)).map { index in
            PhotoItem(
                uid: PhotoUID(volumeID: "test", nodeID: "\(prefix)-\(index)"),
                captureTime: date.addingTimeInterval(Double(max(0, index - busyDayCount + 1)) * 86400),
                mediaType: "image/jpeg")
        }
        return [TimelineSection(id: "library", date: date, title: "", items: items)]
    }

    private func savedTrip(in sections: [TimelineSection]) async throws -> TimelineSearchSuggestion {
        let model = SmartSearchDiscoveryModel { _, _ in nil }
        await model.refresh(
            sections: sections, timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
            indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: false, metadataOnly: true)
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        let row = try #require(
            model.resolvableSuggestions(content: content, snapshot: .disabled).first { $0.kind == .trip })
        return TimelineSearchSuggestion(
            id: row.id, query: row.query, title: row.title, subtitle: row.subtitle,
            systemImage: row.systemImage, kind: row.kind, matchingUIDs: nil,
            representativeUIDs: row.representativeUIDs)
    }

    @Test func indexingProgressDoesNotRestartASelectedRow() async throws {
        let runtime = LibraryRuntimeState()
        let hold = runtime.beginActivity(.search)
        defer { hold.end() }
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { scheduler.reset() }
        let sections = tripSections("progress", busyDayCount: 25)
        let saved = try await savedTrip(in: sections)
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        func apply(_ snapshot: MLSmartSearchSnapshot, placeRevision: Int) {
            scheduler.update(
                sections: sections, timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: snapshot,
                indexedAssetCount: { 10 }, searchEvidence: nil, firstPaintIsSettled: true, placeRevision: placeRevision)
        }
        let before = visualSnapshot(settled: 12, ready: false)
        apply(before, placeRevision: 1)
        let choice = scheduler.beginSavedSelection(saved)
        let waiting = try #require(
            scheduler.savedSelectionRequest(choice, text: saved.query, content: content, snapshot: before, scope: .all))
        let after = visualSnapshot(settled: 23, ready: false)
        apply(after, placeRevision: 2)
        #expect(
            scheduler.savedSelectionRequest(choice, text: saved.query, content: content, snapshot: after, scope: .all)
                == waiting)
        guard case .resolved(let current) = await scheduler.resolveSavedSelection(waiting) else {
            Issue.record("indexing progress retired the pending trip")
            return
        }
        #expect(current.id == saved.id)
    }

    @Test(arguments: [25, 26]) func aSavedTripWaitsForProofOfItsMembership(busyDayCount: Int) async throws {
        let runtime = LibraryRuntimeState()
        let hold = runtime.beginActivity(.search)
        defer { hold.end() }
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
        defer { scheduler.reset() }
        let sections = tripSections("authority", busyDayCount: busyDayCount)
        let saved = try await savedTrip(in: sections)
        let items = sections.flatMap(\.items)
        let removed = try #require(items.prefix(busyDayCount).first { !saved.representativeUIDs.contains($0.uid) })
        let partial = [
            TimelineSection(
                id: "library", date: sections[0].date, title: "",
                items: items.filter {
                    $0.uid != removed.uid
                })
        ]
        func apply(_ sections: [TimelineSection], revision: UInt64, authority: SourceInventoryAuthority) {
            scheduler.update(
                sections: sections, timelineRevision: revision, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                indexedAssetCount: { 0 }, searchEvidence: nil, firstPaintIsSettled: true, inventoryAuthority: authority)
        }
        func request(
            _ choice: SmartSearchDiscoveryScheduler.SavedSelection, revision: UInt64
        ) throws
            -> SmartSearchDiscoveryScheduler.SavedSelectionRequest
        {
            try #require(
                scheduler.savedSelectionRequest(
                    choice, text: saved.query,
                    content: SmartSearchContentIdentity(timelineRevision: revision, favoriteUIDs: []),
                    snapshot: .disabled, scope: .all))
        }
        apply(partial, revision: 1, authority: .cached)
        let choice = scheduler.beginSavedSelection(saved)
        let incomplete = try request(choice, revision: 1)
        func checkCachedPartial(_ result: SmartSearchSavedSelection) {
            if busyDayCount == 25 {
                #expect(result == .waiting)
            } else if case .resolved(let row) = result {
                #expect(row.id == saved.id)
                #expect(row.matchingUIDs == Set(items.prefix(busyDayCount).map(\.uid)).subtracting([removed.uid]))
            } else {
                Issue.record("a qualifying cached trip should use the current membership")
            }
        }
        checkCachedPartial(await scheduler.resolveSavedSelection(incomplete))
        await scheduler.discovery.refresh(
            sections: partial, timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
            indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: false, metadataOnly: true)
        checkCachedPartial(await scheduler.resolveSavedSelection(try request(choice, revision: 1)))
        if busyDayCount == 25 {
            #expect(
                scheduler.discovery.rebind(
                    saved, content: SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: []),
                    snapshot: .disabled, inventoryIsAuthoritative: false) == .pending)
            apply(partial, revision: 1, authority: .authoritative)
            #expect(await scheduler.resolveSavedSelection(try request(choice, revision: 1)) == .ended)
        }
        apply(sections, revision: 2, authority: .cached)
        let restored = try request(choice, revision: 2)
        func checkComplete(_ result: SmartSearchSavedSelection) {
            guard case .resolved(let row) = result else {
                Issue.record("the selected trip has its complete membership")
                return
            }
            #expect(row.id == saved.id)
            #expect(row.matchingUIDs == Set(items.prefix(busyDayCount).map(\.uid)))
        }
        checkComplete(await scheduler.resolveSavedSelection(restored))
        await scheduler.discovery.refresh(
            sections: sections, timelineRevision: 2, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
            indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: false, metadataOnly: true)
        let published = try request(choice, revision: 2)
        checkComplete(await scheduler.resolveSavedSelection(published))
        apply(sections, revision: 2, authority: .authoritative)
        let proven = try request(choice, revision: 2)
        #expect(proven != restored)
        guard case .resolved(let fresh) = await scheduler.resolveSavedSelection(proven) else {
            Issue.record("the selected trip needs the complete library")
            return
        }
        #expect(fresh.matchingUIDs == Set(items.prefix(busyDayCount).map(\.uid)))
    }

    #if DEBUG
        @Test func aRetiredForegroundTripCannotSupplyRowsToAnotherLibrary() async throws {
            let runtime = LibraryRuntimeState()
            let hold = runtime.beginActivity(.search)
            defer { hold.end() }
            let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { scheduler.reset() }
            let first = tripSections("first", busyDayCount: 25)
            let second = tripSections("second", busyDayCount: 25)
            let saved = try await savedTrip(in: first)
            let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
            func request(_ sections: [TimelineSection]) throws -> SmartSearchDiscoveryScheduler.SavedSelectionRequest {
                scheduler.update(
                    sections: sections, timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: .disabled,
                    indexedAssetCount: { 0 }, searchEvidence: nil)
                return try #require(
                    scheduler.savedSelectionRequest(
                        scheduler.beginSavedSelection(saved), text: saved.query, content: content,
                        snapshot: .disabled, scope: .all))
            }
            let a = try request(first)
            let (entered, markEntered) = AsyncStream<Void>.makeStream()
            let (held, release) = AsyncStream<Void>.makeStream()
            scheduler.foregroundRowsWillStoreForTesting = {
                markEntered.finish()
                for await _ in held {}
            }
            let retired = Task { _ = await scheduler.resolveSavedSelection(a) }
            for await _ in entered {}
            scheduler.reset()
            scheduler.foregroundRowsWillStoreForTesting = nil
            release.finish()
            await retired.value
            guard case .resolved(let fresh) = await scheduler.resolveSavedSelection(try request(second)) else {
                Issue.record("the second library must resolve its own trip")
                return
            }
            #expect(fresh.matchingUIDs == Set(second.flatMap(\.items).prefix(25).map(\.uid)))
        }

        @Test func aSavedConceptRetriesEvidenceWhileSearchIsActive() async throws {
            let runtime = LibraryRuntimeState()
            let scheduler = SmartSearchDiscoveryScheduler(
                runtimeState: runtime, debounce: .zero, retryDelays: [.zero]
            ) { _, _ in nil }
            defer { scheduler.reset() }
            let sections = tripSections("visual-retry", busyDayCount: 25)
            let uids = sections.flatMap(\.items).map(\.uid)
            let snapshot = visualSnapshot(settled: uids.count, ready: true)
            let probe = EvidenceProbe()
            func apply(revision: UInt64) {
                scheduler.update(
                    sections: sections, timelineRevision: revision, favoriteUIDs: [], coordinates: [],
                    snapshot: snapshot,
                    indexedAssetCount: { uids.count },
                    searchEvidence: {
                        try await probe.retryableQuery(
                            sensitive: uids[0], scanned: Set(uids), conceptUIDs: Array(uids[1...8]))
                    })
            }
            apply(revision: 1)
            await scheduler.settleForTesting()
            let shown = try #require(scheduler.discovery.forYou.first { $0.kind == .concept })
            let saved = TimelineSearchSuggestion(
                id: shown.id, query: shown.query, title: shown.title, subtitle: shown.subtitle,
                systemImage: shown.systemImage, kind: shown.kind, matchingUIDs: nil,
                representativeUIDs: shown.representativeUIDs)
            scheduler.reset()
            let hold = runtime.beginActivity(.search)
            defer { hold.end() }
            await probe.failNext(1)
            let before = await probe.calls
            apply(revision: 2)
            let request = try #require(
                scheduler.savedSelectionRequest(
                    scheduler.beginSavedSelection(saved), text: saved.query,
                    content: SmartSearchContentIdentity(timelineRevision: 2, favoriteUIDs: []), snapshot: snapshot,
                    scope: .all))
            guard case .resolved(let fresh) = await scheduler.resolveSavedSelection(request) else {
                Issue.record("a transient evidence error must not strand the saved concept")
                return
            }
            #expect(fresh.matchingUIDs == shown.matchingUIDs)
            #expect(await probe.calls == before + 2)
        }

        @Test func aSelectedFavoritesChipTracksEditsDuringActiveSearch() async throws {
            let runtime = LibraryRuntimeState()
            let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { scheduler.reset() }
            let sections = tripSections("favorite-chip", busyDayCount: 25)
            let favorites = Set(sections.flatMap(\.items).prefix(8).map(\.uid))
            func update(_ favorites: Set<PhotoUID>) {
                scheduler.update(
                    sections: sections, timelineRevision: 1, favoriteUIDs: favorites, coordinates: [], smartSearch: nil)
            }
            update(favorites)
            await scheduler.settleForTesting()
            let chip = try #require(scheduler.discovery.chips.first { $0.isFavoritesChip })
            let removed = try #require(favorites.first)
            let visible = favorites.subtracting([removed])
            let current = visible.union([PhotoUID(volumeID: "test", nodeID: "outside-library")])
            let hold = runtime.beginActivity(.search)
            defer { hold.end() }
            update(current)
            let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: current)
            guard
                case .keep(let fresh) = scheduler.discovery.rebind(
                    chip, content: content, snapshot: nil, activeFavorites: (sections, current))
            else {
                Issue.record("the favorites chip must update while search holds the landing refresh")
                return
            }
            #expect(fresh.matchingUIDs == visible)
            #expect(fresh.subtitle == TimelineSearchDiscovery.countText(visible.count))

            for ineligible in [Set(visible.prefix(1)), Set(sections.flatMap(\.items).map(\.uid))] {
                update(ineligible)
                let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: ineligible)
                #expect(
                    scheduler.discovery.rebind(
                        chip, content: content, snapshot: nil, activeFavorites: (sections, ineligible)) == .drop)
            }
        }
    #endif

    private actor EvidenceProbe {
        var calls = 0
        var placeCalls = 0
        func placeName() -> String {
            placeCalls += 1
            return "Vienna"
        }
        var failuresRemaining = 0
        func failNext(_ count: Int) { failuresRemaining = count }
        func retryableQuery(
            sensitive: PhotoUID, scanned: Set<PhotoUID>? = nil, conceptUIDs: [PhotoUID] = []
        ) throws -> MLSearchBatchResults {
            if failuresRemaining > 0 {
                failuresRemaining -= 1
                calls += 1
                throw MLSmartSearchQueryError.unavailable
            }
            return query(sensitive: sensitive, conceptUIDs: conceptUIDs, scanned: scanned)
        }
        nonisolated static func evidence(
            sensitive: [PhotoUID], scanned: Set<PhotoUID>, conceptUIDs: [PhotoUID] = []
        ) -> MLSearchBatchResults {
            let descriptor = MLModelDescriptor(identifier: "fixture", version: 1, embeddingDimension: 3)
            let prompts =
                MLSearchConceptCatalog.sensitivePrompts.map { ($0, sensitive) }
                + MLSearchConceptCatalog.curated.map { ($0.prompt, conceptUIDs) }
            return MLSearchBatchResults(
                results: prompts.map { prompt, uids in
                    MLSearchResults(
                        descriptor: descriptor, queryText: prompt,
                        results: uids.map { MLSearchResult(uid: $0, score: 1) })
                }, scannedUIDs: MLScannedUIDMembership(scanned))
        }
        func query(
            sensitive: PhotoUID, conceptUIDs: [PhotoUID] = [], scanned: Set<PhotoUID>? = nil
        ) -> MLSearchBatchResults {
            calls += 1
            return Self.evidence(
                sensitive: [sensitive],
                scanned: scanned ?? Set((0..<8).map { PhotoUID(volumeID: "v", nodeID: "\($0)") }),
                conceptUIDs: conceptUIDs)
        }
    }

    #if DEBUG
        @Test(arguments: [false, true]) func evidenceIsReleasedOnMemoryPressureOrVisualDisablement(
            disableVisual: Bool
        ) async throws {
            let runtime = LibraryRuntimeState()
            let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in nil }
            defer { scheduler.reset() }
            let probe = EvidenceProbe()
            let items = (0..<8).map {
                PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
            }
            func apply(visual: Bool, favorites: Set<PhotoUID>) {
                scheduler.update(
                    sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                    timelineRevision: 1, favoriteUIDs: favorites, coordinates: [],
                    snapshot: visual ? visualSnapshot(settled: 8, ready: true) : nil,
                    indexedAssetCount: { visual ? 8 : 0 },
                    searchEvidence: { await probe.query(sensitive: items[0].uid) })
            }
            let favorites = Set(items.map(\.uid))
            apply(visual: true, favorites: favorites)
            for _ in 0..<200 where scheduler.cachedEvidenceAssetCount == 0 || scheduler.isRefreshing {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(scheduler.cachedEvidenceAssetCount == 8)
            let originalRows = scheduler.discovery.forYou
            if disableVisual {
                apply(visual: false, favorites: favorites)
            } else {
                runtime.update { $0.memoryPressure = .critical }
            }
            for _ in 0..<200 where scheduler.cachedEvidenceAssetCount != 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(scheduler.cachedEvidenceAssetCount == 0)
            if !disableVisual { #expect(scheduler.discovery.forYou == originalRows) }
            runtime.update { $0.memoryPressure = .normal }
            apply(visual: true, favorites: Set(items.dropFirst().map(\.uid)))
            for _ in 0..<200 where await probe.calls < 2 || scheduler.isRefreshing {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await probe.calls == 2, "a later content refresh must rebuild evicted evidence")
            #expect(!scheduler.discovery.forYou.flatMap(\.representativeUIDs).contains(items[0].uid))
        }
    #endif

    private actor CancellationProbe {
        var started = false
        var cancelled = false
        func wait() async throws -> MLSearchBatchResults {
            started = true
            do { try await Task.sleep(for: .seconds(60)) } catch {
                cancelled = true
                throw error
            }
            return MLSearchBatchResults(results: [], scannedUIDs: [])
        }
    }

    /// Waits until `condition` holds. The limit is far above any loaded machine and only ends a hung test.
    private func waitUntilHangLimit(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(300)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    }

    private func visualSnapshot(settled: Int, ready: Bool) -> MLSmartSearchSnapshot {
        let total = ready ? settled : 100
        let progress = MLSmartSearchAggregateProgress(
            totalWorkUnits: total, settledWorkUnits: settled, permanentlyUnavailableAssets: 0)
        let coverage = MLIndexCoverage(total: total, indexed: settled, permanentlyUnindexable: 0)
        return MLSmartSearchSnapshot(
            isEnabled: true, selectedModelID: MLModelID("visual-model"),
            phase: ready ? .ready(coverage) : .waiting(coverage),
            installedModelBytes: 0, availableModels: [], isSearchAvailable: true,
            indexingState: ready ? .ready(progress) : .waiting(progress))
    }

    @Test(arguments: [false, true], [false, true]) func slowPlaceNamesDoNotDelaySafeMetadataPreviews(
        startsWithoutCoverage: Bool, hasMetadataRows: Bool
    ) async throws {
        let (entered, didEnter) = AsyncStream<Void>.makeStream()
        let (release, doRelease) = AsyncStream<Void>.makeStream()
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: LibraryRuntimeState(), debounce: .zero) { _, _ in
            didEnter.yield()
            for await _ in release { break }
            return "Vienna"
        }
        defer {
            doRelease.finish()
            didEnter.finish()
            scheduler.reset()
        }
        let probe = EvidenceProbe()
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        let sensitive = items[0].uid
        if startsWithoutCoverage {
            scheduler.update(
                sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
                timelineRevision: 1, favoriteUIDs: hasMetadataRows ? Set(items.map(\.uid)) : [], coordinates: [],
                snapshot: visualSnapshot(settled: 0, ready: false), indexedAssetCount: { 0 },
                searchEvidence: { await probe.query(sensitive: sensitive, conceptUIDs: items.map(\.uid)) })
            try await Task.sleep(for: .milliseconds(25))
            #expect(await probe.calls == 0)
            #expect(!scheduler.discovery.hasComputed)
        }
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
            timelineRevision: 1, favoriteUIDs: hasMetadataRows ? Set(items.map(\.uid)) : [],
            coordinates: items.map {
                PhotoCoordinate(uid: $0.uid, latitude: 48.2, longitude: 16.3, date: $0.captureTime)
            },
            snapshot: visualSnapshot(settled: 100, ready: true), indexedAssetCount: { 8 },
            searchEvidence: { await probe.query(sensitive: sensitive, conceptUIDs: items.map(\.uid)) })
        for await _ in entered { break }
        #expect(await probe.calls == 1)
        let previews = scheduler.discovery.forYou.flatMap(\.representativeUIDs)
        #expect(!previews.isEmpty)
        #expect(!previews.contains(sensitive))
    }

    private func update(_ scheduler: SmartSearchDiscoveryScheduler, revision: UInt64) {
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)],
            timelineRevision: revision, favoriteUIDs: Set(items.map(\.uid)), coordinates: [], smartSearch: nil
        )
    }

    @Test func enteringSearchDuringRefreshKeepsTheLastPublishedSuggestionsUsable() async throws {
        let runtime = LibraryRuntimeState()
        let (entered, didEnter) = AsyncStream<Void>.makeStream()
        let (release, doRelease) = AsyncStream<Void>.makeStream()
        let scheduler = SmartSearchDiscoveryScheduler(runtimeState: runtime, debounce: .zero) { _, _ in
            didEnter.yield()
            for await _ in release { break }
            return "Vienna"
        }
        defer { scheduler.reset() }
        let items = (0..<8).map {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)], timelineRevision: 1,
            favoriteUIDs: Set(items.map(\.uid)), coordinates: [], smartSearch: nil)
        for _ in 0..<200 where scheduler.discovery.settledContent == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let original = scheduler.discovery
        let rows = original.forYou
        scheduler.update(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)], timelineRevision: 2,
            favoriteUIDs: Set(items.map(\.uid)),
            coordinates: items.map {
                PhotoCoordinate(uid: $0.uid, latitude: 48.2082, longitude: 16.3738, date: $0.captureTime)
            }, smartSearch: nil
        )
        for await _ in entered { break }
        let search = runtime.beginActivity(.search)
        for _ in 0..<200 where scheduler.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(scheduler.discovery === original)
        #expect(scheduler.discovery.computedContent?.timelineRevision == 1)
        #expect(scheduler.discovery.forYou == rows)
        doRelease.yield()
        search.end()
        for _ in 0..<200 where scheduler.discovery.computedContent?.timelineRevision != 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(scheduler.discovery.computedContent?.timelineRevision == 2)
    }
}
