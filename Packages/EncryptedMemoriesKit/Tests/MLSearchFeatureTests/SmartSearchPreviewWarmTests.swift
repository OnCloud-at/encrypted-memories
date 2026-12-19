import Foundation
import MLSearchCore
import PhotosCore
import Testing
import TimelineCore

@testable import MLSearchFeature

/// Which previews a landing decodes before its rows show, and when a publish gives up waiting for them.
@MainActor @Suite struct SmartSearchPreviewWarmTests {
    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

    /// One photo on each of 24 days of a past summer: enough for a season row with previews. The scheduler tests use
    /// the same photos.
    static let summerItems: [PhotoItem] = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return (0..<24).map { index in
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "\(index)"),
                captureTime: calendar.date(from: DateComponents(year: 2023, month: 7, day: 1 + index, hour: 12))!,
                mediaType: "image/jpeg")
        }
    }()
    private static let summer = [TimelineSection(id: "all", date: Date(), title: "", items: summerItems)]

    private actor Calls {
        var uids: [[PhotoUID]] = []
        func record(_ batch: [PhotoUID]) { uids.append(batch) }
    }

    @Test func theFirstScreenHasSixRowsWithTwoPreviewsEach() {
        let rows = (0..<12).map { row in
            TimelineSearchSuggestion(
                id: "row\(row)", query: "row\(row)", title: "row\(row)", subtitle: nil, systemImage: "photo",
                kind: .trip, matchingUIDs: [],
                representativeUIDs: (0..<3).map { PhotoUID(volumeID: "v", nodeID: "\(row)-\($0)") })
        }
        let expected = (0..<6).flatMap { row in (0..<2).map { PhotoUID(volumeID: "v", nodeID: "\(row)-\($0)") } }
        #expect(SmartSearchDiscoveryModel.previewUIDs(of: rows) == expected)
        let repeated = [rows[0], rows[0]]
        #expect(SmartSearchDiscoveryModel.previewUIDs(of: repeated).count == 2, "a preview is listed once")
    }

    /// A pass that clears the concept rows moves the rows below them up: their previews are decoded first, in a
    /// step of its own.
    @Test func rowsThatMoveUpAreDecodedBeforeTheyShow() async {
        let model = SmartSearchDiscoveryModel(refreshPolicy: .continuous) { _, _ in nil }
        let calls = Calls()
        await model.refresh(
            sections: Self.summer, timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: nil,
            indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: true,
            warmPreviews: { await calls.record($0) })
        #expect(model.hasComputed)
        let count = await calls.uids.count
        #expect(count == 3, "the metadata step, the step that clears the concept rows and the place step decode")
        #expect(await calls.uids.allSatisfy { !$0.isEmpty })
    }

    /// A newer refresh or a cancellation during the decode stops the older publish.
    @Test func aPublishThatANewerRefreshOrACancellationOvertookDoesNotShow() async {
        let newer = SmartSearchDiscoveryModel(refreshPolicy: .continuous) { _, _ in nil }
        await newer.refresh(
            sections: Self.summer, timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: nil,
            indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: false,
            warmPreviews: { _ in
                await newer.refresh(
                    sections: Self.summer, timelineRevision: 2, favoriteUIDs: [], coordinates: [], snapshot: nil,
                    indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: false)
            })
        #expect(newer.computedContent?.timelineRevision == 2, "the older refresh does not publish after the newer")

        let cancelled = SmartSearchDiscoveryModel(refreshPolicy: .continuous) { _, _ in nil }
        let holder = TaskHolder()
        holder.task = Task {
            await cancelled.refresh(
                sections: Self.summer, timelineRevision: 1, favoriteUIDs: [], coordinates: [], snapshot: nil,
                indexedAssetCount: { 0 }, search: nil, includeVisualConcepts: false,
                warmPreviews: { _ in await holder.cancel() })
        }
        await holder.task?.value
        #expect(!cancelled.hasComputed, "a cancelled refresh does not publish")
    }

    @MainActor private final class TaskHolder {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel() }
    }
}
