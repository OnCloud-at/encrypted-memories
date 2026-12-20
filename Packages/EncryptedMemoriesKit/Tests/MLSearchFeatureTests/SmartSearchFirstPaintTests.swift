import Foundation
import MLSearchCore
import PhotosCore
import Testing
import TimelineCore

@testable import MLSearchFeature

/// What the saved rows of a cold start may hold and show.
@Suite struct SmartSearchFirstPaintTests {
    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

    private func row(
        _ id: String, kind: TimelineSearchSuggestionKind, matching: Set<PhotoUID>? = nil,
        representatives: [PhotoUID] = []
    ) -> TimelineSearchSuggestion {
        TimelineSearchSuggestion(
            id: id, query: id, title: id, subtitle: "3", systemImage: "photo", kind: kind,
            matchingUIDs: matching, representativeUIDs: representatives)
    }

    private func snapshot(
        _ rows: [TimelineSearchSuggestion], forYou: [String]? = nil, chips: [String] = []
    ) -> SmartSearchDiscoveryModel.PersistedSnapshot {
        SmartSearchDiscoveryModel.PersistedSnapshot(
            candidates: rows, forYouIDs: forYou ?? rows.map(\.id), chipIDs: chips, showsSmartSearchHint: false,
            visualAvailability: nil, visualCompletedWhenReady: false, placeNames: [:], placeNamesLocale: "x")
    }

    private static let off = MLSearchFirstPaintState(isEnabled: false, selectedModelID: nil, activatedRevision: nil)
    private static let visual = MLSearchFirstPaintState(
        isEnabled: true, selectedModelID: MLModelID("visual-model"), activatedRevision: "rev1")

    @Test func theRecordHoldsNoResultSetAndOnlyRowsThatTheLibraryCanConfirm() throws {
        let previews = [uid("1"), uid("2"), uid("3")]
        let all: Set = [uid("1"), uid("2"), uid("3"), uid("4")]
        let rows = [
            row("concept", kind: .concept, matching: all, representatives: previews),
            row("trip", kind: .trip, matching: all, representatives: previews),
            row("place", kind: .place, matching: all, representatives: previews),
            row("season-place", kind: .placeSeason, matching: all, representatives: previews),
            row("today", kind: .onThisDay, matching: all, representatives: previews),
            row("favorites", kind: .favorites, matching: all, representatives: previews),
            row("media:\(PhotoTag.favorites.rawValue)", kind: .mediaType, matching: all, representatives: previews),
            row("media:\(PhotoTag.videos.rawValue)", kind: .mediaType, matching: all, representatives: previews),
        ]
        let saved = snapshot(
            rows, forYou: rows.prefix(6).map(\.id), chips: rows.suffix(2).map(\.id))
        let paint = SmartSearchFirstPaint.make(from: saved, state: Self.visual)
        #expect(paint.forYouIDs == ["concept", "trip"])
        #expect(paint.chipIDs == ["media:\(PhotoTag.videos.rawValue)"])
        #expect(paint.rows.allSatisfy { $0.matchingUIDs == nil })
        #expect(paint.rows.allSatisfy { $0.representativeUIDs == [uid("1"), uid("2")] })

        let decoded = try #require(try SmartSearchFirstPaint.decode(from: paint.encoded(), state: Self.visual))
        #expect(decoded == paint)
        let newRevision = MLSearchFirstPaintState(
            isEnabled: true, selectedModelID: MLModelID("visual-model"), activatedRevision: "rev2")
        #expect(try SmartSearchFirstPaint.decode(from: paint.encoded(), state: newRevision) == nil)
        // A descriptor that changed alone, with the same revision, makes the record unusable.
        let newDescriptor = MLSearchFirstPaintState(
            isEnabled: true, selectedModelID: MLModelID("visual-model"), activatedRevision: "rev1",
            activatedDescriptor: MLModelDescriptor(identifier: "visual-model", version: 2, embeddingDimension: 3))
        #expect(try SmartSearchFirstPaint.decode(from: paint.encoded(), state: newDescriptor) == nil)
        #expect(try SmartSearchFirstPaint.decode(from: paint.encoded(), state: Self.off) == nil)
        let older = SmartSearchFirstPaint(
            version: SmartSearchFirstPaint.version + 1, state: Self.visual, language: paint.language,
            rows: paint.rows, forYouIDs: paint.forYouIDs, chipIDs: paint.chipIDs)
        #expect(try SmartSearchFirstPaint.decode(from: older.encoded(), state: Self.visual) == nil)
    }

    @Test func aRowIsShownOnlyWhileTheLibraryHoldsEveryPreview() throws {
        let rows = [
            row("a", kind: .trip, representatives: [uid("1"), uid("2")]),
            row("b", kind: .trip, representatives: [uid("3")]),
            row("c", kind: .trip, representatives: []),
        ]
        let paint = SmartSearchFirstPaint.make(from: snapshot(rows), state: Self.off)
        let kept = try #require(paint.keeping(previewsIn: [uid("1"), uid("2")]))
        #expect(kept.forYouIDs == ["a"], "a row without a preview or with a removed preview is not shown")
        #expect(kept.removing(photos: [uid("2")]) == nil, "no row stays")
    }

    /// The photo of the last For You row leaves: the chip rows that do not show it stay.
    @Test func chipRowsStayWhenTheLastForYouRowLeaves() throws {
        let rows = [
            row("trip", kind: .trip, representatives: [uid("1")]),
            row("media:\(PhotoTag.videos.rawValue)", kind: .mediaType, representatives: [uid("2")]),
        ]
        let paint = SmartSearchFirstPaint.make(
            from: snapshot(rows, forYou: ["trip"], chips: [rows[1].id]), state: Self.off)
        let kept = try #require(paint.removing(photos: [uid("1")]))
        #expect(kept.forYouIDs.isEmpty)
        #expect(kept.chipIDs == [rows[1].id])
    }

    @Test func anEditedFileCannotBringAResultSetOrAnIneligibleRow() throws {
        let forged = SmartSearchFirstPaint(
            version: SmartSearchFirstPaint.version, state: Self.off, language: SmartSearchFirstPaint.currentLanguage,
            rows: [
                row("place", kind: .place, matching: [uid("1")], representatives: [uid("1")]),
                row("trip", kind: .trip, matching: [uid("1")], representatives: [uid("1"), uid("2"), uid("3")]),
            ],
            forYouIDs: ["place", "trip"], chipIDs: [])
        let decoded = try #require(try SmartSearchFirstPaint.decode(from: forged.encoded(), state: Self.off))
        #expect(decoded.forYouIDs == ["trip"])
        #expect(decoded.rows.allSatisfy { $0.matchingUIDs == nil && $0.representativeUIDs.count <= 2 })
    }

    /// A saved row shows only for its search state. Its title runs as text and is a saved selection until the
    /// exact restore gives it a result set; then the restored rows replace every saved row.
    @MainActor @Test func aSavedRowShowsForItsSearchStateUntilTheExactResultReplacesIt() throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background) { _, _ in nil }
        let saved = row("trip", kind: .trip, representatives: [uid("1")])
        let paint = SmartSearchFirstPaint.make(from: snapshot([saved]), state: Self.off)
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        #expect(model.installFirstPaint(paint))
        let shown = try #require(model.forYou(content: content, snapshot: nil).first)
        #expect(model.forYou(content: content, snapshot: .modelSelectedForTesting).isEmpty)
        #expect(model.commitDecision(for: "trip", content: content, snapshot: nil, scope: .all) == .savedRow(shown))
        #expect(model.commitDecision(for: "trip", content: content, snapshot: nil, scope: .text) == .text)
        #expect(model.savedSelection(shown, text: "trip", content: content, snapshot: nil, scope: .all) == .waiting)
        #expect(model.savedSelection(shown, text: "trips", content: content, snapshot: nil, scope: .all) == .ended)

        let full = row("trip", kind: .trip, matching: [uid("1"), uid("2")], representatives: [uid("1")])
        model.restore(snapshot([full]), content: content, isExactContent: true)
        #expect(model.firstPaint == nil)
        #expect(model.forYou(content: content, snapshot: nil) == [full])
        #expect(
            model.savedSelection(shown, text: "trip", content: content, snapshot: nil, scope: .all) == .resolved(full))
        #expect(!model.installFirstPaint(paint), "computed rows are never replaced by saved rows")
    }

    /// Saved rows never make the list longer than a computed list can be.
    @MainActor @Test func savedRowsKeepTheLimit() throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background) { _, _ in nil }
        let rows = (0..<14).map { row("trip:\($0)", kind: .trip, representatives: [uid("\($0)")]) }
        #expect(model.installFirstPaint(SmartSearchFirstPaint.make(from: snapshot(rows), state: Self.off)))
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        #expect(model.forYou(content: content, snapshot: nil).count == SmartSearchDiscoveryModel.forYouLimit)
    }

    /// Only a suggestion without a result set is a saved row. One that a step replaced before it was selected
    /// keeps waiting for its replacement and ends when a decisive result has none.
    @MainActor @Test func aSelectedRowThatAStepReplacedIsDecidedByTheResult() throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background) { _, _ in nil }
        let gone = SmartSearchFirstPaint.make(
            from: snapshot([row("trip:gone", kind: .trip, representatives: [uid("1")])]), state: Self.off
        ).forYouRows()[0]
        let structured = row("trip:gone", kind: .trip, matching: [uid("1")], representatives: [uid("1")])
        #expect(SmartSearchDiscoveryModel.isSavedRow(gone))
        #expect(!SmartSearchDiscoveryModel.isSavedRow(structured))
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        #expect(model.savedSelection(gone, text: "trip:gone", content: content, snapshot: nil, scope: .all) == .waiting)
        let other = row("trip:other", kind: .trip, matching: [uid("2")], representatives: [uid("2")])
        model.restore(snapshot([other]), content: content, isExactContent: true)
        #expect(
            model.savedSelection(gone, text: "trip:gone", content: content, snapshot: nil, scope: .all) == .ended,
            "an exact result without the row ends the wait")
    }

    /// A provisional restore keeps the saved rows that it lacks; a row it has takes the saved row's place.
    @MainActor @Test func aProvisionalRestoreKeepsTheSavedRowsThatItLacks() throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background) { _, _ in nil }
        let rows = [
            row("trip", kind: .trip, representatives: [uid("1")]),
            row("season", kind: .season, representatives: [uid("2")]),
        ]
        #expect(model.installFirstPaint(SmartSearchFirstPaint.make(from: snapshot(rows), state: Self.off)))
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        let restored = row("season", kind: .season, matching: [uid("2"), uid("3")], representatives: [uid("2")])
        model.restore(snapshot([restored]), content: content, isExactContent: false)
        let shown = model.forYou(content: content, snapshot: nil)
        #expect(shown.map(\.id) == ["trip", "season"])
        #expect(shown.last == restored)
    }

    @MainActor @Test func aProvisionalRestoreDoesNotEndASelectedTripItCannotResolve() throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background) { _, _ in nil }
        let previews = [uid("first"), uid("second")]
        let trip = row("trip", kind: .trip, matching: Set(previews + [uid("removed")]), representatives: previews)
        let season = row("season", kind: .season, matching: Set(previews), representatives: previews)
        let stored = snapshot([trip, season])
        let paint = SmartSearchFirstPaint.make(from: stored, state: Self.off)
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        #expect(model.installFirstPaint(paint))
        let selected = try #require(model.forYou(content: content, snapshot: nil).first)

        let date = Date(timeIntervalSince1970: 0)
        let items = previews.map { PhotoItem(uid: $0, captureTime: date, mediaType: "image/jpeg") }
        let sections = [TimelineSection(id: "library", date: date, title: "", items: items)]
        let provisional = try #require(stored.provisional(sections: sections, favorites: []))
        model.restore(provisional, content: content, isExactContent: false)
        #expect(model.savedSelection(selected, text: "trip", content: content, snapshot: nil, scope: .all) == .waiting)
    }

    @MainActor @Test func aFavoritesEditWithdrawsTheFavoritesChipBeforeARefresh() throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background) { _, _ in nil }
        let favorites: Set = [uid("first"), uid("second")]
        let trip = row("trip", kind: .trip, matching: favorites)
        let chip = row("media:\(PhotoTag.favorites.rawValue)", kind: .mediaType, matching: favorites)
        let oldContent = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: favorites)
        model.restore(
            snapshot([trip, chip], forYou: [trip.id], chips: [chip.id]), content: oldContent, isExactContent: true)
        #expect(model.chips.map(\.id) == [chip.id])

        model.invalidateRows(affectedUIDs: [], favoritesChanged: true, locationsChanged: false)
        #expect(model.chips.isEmpty)
        #expect(model.forYou.map(\.id) == [trip.id])
    }

    /// The answer of the first install attempt: later steps of the refresh publish rows, and then no install works.
    private actor Installed {
        var value: Bool?
        func record(_ installed: Bool) { value = value ?? installed }
    }

    /// Ends the refresh that it started at its second decode: its first rows are published, and no result is complete.
    @MainActor private final class Interruption {
        var task: Task<Void, Never>?
        private var calls = 0
        func decoded() {
            calls += 1
            if calls == 2 { task?.cancel() }
        }
    }

    enum ComputedBeforeTheInstall: String, CaseIterable { case aCompleteResult, someKinds }

    /// Saved rows that were read before a result computed their kind, or before a complete result replaced them, do
    /// not come back when the library changes and the model has no rows again.
    @MainActor @Test(arguments: ComputedBeforeTheInstall.allCases) func savedRowsDoNotReturnAfterAResultComputedThem(
        _ computed: ComputedBeforeTheInstall
    ) async throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .continuous) { _, _ in nil }
        let items = SmartSearchPreviewWarmTests.summerItems
        let sections = [TimelineSection(id: "all", date: Date(), title: "", items: items)]
        func refresh(revision: UInt64, warm: SmartSearchDiscoveryModel.PreviewWarmer? = nil) async {
            await model.refresh(
                sections: sections, timelineRevision: revision, favoriteUIDs: [], coordinates: [], snapshot: nil,
                indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: false, warmPreviews: warm)
        }
        let interruption = Interruption()
        switch computed {
        case .aCompleteResult: await refresh(revision: 1)
        case .someKinds:
            interruption.task = Task { await refresh(revision: 1) { _ in await interruption.decoded() } }
            await interruption.task?.value
        }
        try #require(model.hasComputed)
        try #require(model.lastRefreshCompleted == (computed == .aCompleteResult))
        let saved = row(
            "saved", kind: computed == .aCompleteResult ? .concept : .trip, representatives: [items[0].uid])
        let paint = SmartSearchFirstPaint.make(from: snapshot([saved]), state: Self.off)
        // The rows were read before the result, and the library changes while the previews decode.
        let installed = Installed()
        await refresh(revision: 2) { _ in
            await installed.record(await MainActor.run { model.installFirstPaint(paint) })
        }
        try #require(await installed.value != nil, "the refresh decoded its previews")
        #expect(await installed.value == false)
        #expect(model.firstPaint == nil)
    }

    /// A pass that cannot compute visual concepts keeps the saved concept rows; the metadata rows it computes
    /// replace the saved ones of their kinds.
    @MainActor @Test func aMetadataPassKeepsTheSavedConceptRows() async throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background) { _, _ in nil }
        let items = (0..<8).map {
            PhotoItem(uid: uid("\($0)"), captureTime: Date(timeIntervalSince1970: 0), mediaType: "image/jpeg")
        }
        let rows = [
            row("concept:dogs", kind: .concept, representatives: [items[1].uid]),
            row("trip:gone", kind: .trip, representatives: [items[2].uid]),
        ]
        #expect(model.installFirstPaint(SmartSearchFirstPaint.make(from: snapshot(rows), state: Self.visual)))
        let snapshot = MLSmartSearchSnapshot.modelSelectedForTesting
        await model.refresh(
            sections: [TimelineSection(id: "all", date: Date(), title: "", items: items)], timelineRevision: 1,
            favoriteUIDs: [], coordinates: [], snapshot: snapshot, indexedAssetCount: { 0 }, search: nil,
            includeVisualConcepts: false, metadataOnly: true)
        let shown = model.forYou(
            content: SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: []), snapshot: snapshot)
        #expect(shown.contains { $0.id == "concept:dogs" })
        #expect(!shown.contains { $0.id == "trip:gone" }, "the metadata pass computed the trips")
    }
}
extension MLSmartSearchSnapshot {
    /// Smart Search on with a model: another search state than the one the saved rows were made for.
    fileprivate static var modelSelectedForTesting: MLSmartSearchSnapshot {
        MLSmartSearchSnapshot(
            isEnabled: true, selectedModelID: MLModelID("visual-model"), phase: .selectingModel,
            installedModelBytes: 0, availableModels: [], isSearchAvailable: false, indexingState: .idle)
    }
}
