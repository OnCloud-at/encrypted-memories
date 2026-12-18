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
        let paint = SmartSearchFirstPaint.make(from: saved, identity: "id")
        #expect(paint.forYouIDs == ["concept", "trip"])
        #expect(paint.chipIDs == ["media:\(PhotoTag.videos.rawValue)"])
        #expect(paint.rows.allSatisfy { $0.matchingUIDs == nil })
        #expect(paint.rows.allSatisfy { $0.representativeUIDs == [uid("1"), uid("2")] })

        let decoded = try #require(try SmartSearchFirstPaint.decode(from: paint.encoded(), identity: "id"))
        #expect(decoded == paint)
        #expect(try SmartSearchFirstPaint.decode(from: paint.encoded(), identity: "other") == nil)
    }

    @Test func aRowIsShownOnlyWhileTheLibraryHoldsEveryPreview() throws {
        let rows = [
            row("a", kind: .trip, representatives: [uid("1"), uid("2")]),
            row("b", kind: .trip, representatives: [uid("3")]),
            row("c", kind: .trip, representatives: []),
        ]
        let paint = SmartSearchFirstPaint.make(from: snapshot(rows), identity: "id")
        let kept = try #require(paint.keeping(previewsIn: [uid("1"), uid("2")]))
        #expect(kept.forYouIDs == ["a"], "a row without a preview or with a removed preview is not shown")
        #expect(kept.removing(photos: [uid("2")]) == nil, "no row stays")
    }

    @Test func anEditedFileCannotBringAResultSetOrAnIneligibleRow() throws {
        let forged = SmartSearchFirstPaint(
            version: SmartSearchFirstPaint.version, identity: "id", language: SmartSearchFirstPaint.currentLanguage,
            rows: [
                row("place", kind: .place, matching: [uid("1")], representatives: [uid("1")]),
                row("trip", kind: .trip, matching: [uid("1")], representatives: [uid("1"), uid("2"), uid("3")]),
            ],
            forYouIDs: ["place", "trip"], chipIDs: [])
        let decoded = try #require(try SmartSearchFirstPaint.decode(from: forged.encoded(), identity: "id"))
        #expect(decoded.forYouIDs == ["trip"])
        #expect(decoded.rows.allSatisfy { $0.matchingUIDs == nil && $0.representativeUIDs.count <= 2 })
    }

    @MainActor @Test func aSavedRowShowsOnlyBeforeTheFirstResultAndOnlyForItsSearchState() throws {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background) { _, _ in nil }
        let paint = SmartSearchFirstPaint.make(
            from: snapshot([row("trip", kind: .trip, representatives: [uid("1")])]),
            identity: SmartSearchFirstPaint.identity(snapshot: nil))
        let content = SmartSearchContentIdentity(timelineRevision: 1, favoriteUIDs: [])
        #expect(model.installFirstPaint(paint))
        #expect(model.forYou(content: content, snapshot: nil).map(\.id) == ["trip"])
        #expect(model.forYou(content: content, snapshot: .modelSelectedForTesting).isEmpty)
        #expect(
            model.commitDecision(for: "trip", content: content, snapshot: nil, scope: .all) == .deferUntilRefresh)
        #expect(model.commitDecision(for: "trip", content: content, snapshot: nil, scope: .text) == .text)

        let full = row("trip", kind: .trip, matching: [uid("1"), uid("2")], representatives: [uid("1")])
        model.restore(snapshot([full]), content: content, isExactContent: true)
        #expect(model.firstPaint == nil)
        #expect(model.forYou(content: content, snapshot: nil) == [full])
        #expect(!model.installFirstPaint(paint), "computed rows are never replaced by saved rows")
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
