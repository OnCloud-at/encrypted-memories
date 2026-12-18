import Foundation
import MediaByteCache
import MediaFeedCore
import PhotosCore
import Testing

@testable import TimelineCore

/// A saved library that the server check proved current is published as the library. The comparison with the shown
/// content decides whether the grid and its identities change, and it must give the answer of a comparison on the
/// main actor.
@Suite struct WarmValidationPublicationTests {
    enum Reread: CaseIterable, Sendable {
        case same, mediaTypeChanged, orderChanged

        /// The content revision and the identity revision after the warm launch. The saved library publishes first;
        /// a changed reread publishes once more.
        var revisions: (content: UInt64, identities: UInt64) {
            switch self {
            case .same: (1, 1)
            case .mediaTypeChanged: (2, 1)
            case .orderChanged: (2, 2)
            }
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: Reread.allCases)
    func aValidatedLibraryPublishesOnlyWhatDiffersFromTheSavedOne(reread: Reread) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = RereadingRepository(reread: reread)
        let feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
        let model = TimelineViewModel(repository: repository, feed: feed)

        await model.load()

        #expect(model.allItems == repository.rereadItems, "the validated reread is what the grid shows")
        #expect(model.wholeLibraryContentRevision == reread.revisions.content)
        #expect(model.wholeLibraryRevision == reread.revisions.identities)
        #expect(await repository.fullLoads == 0, "a validated library needs no listing")
        await feed.stopPrefetch()
    }
}

private actor RereadingRepository: PhotosRepository, LibraryChangeTokenProvider {
    nonisolated let savedItems: [PhotoItem]
    nonisolated let rereadItems: [PhotoItem]
    private var cachedReads = 0
    private(set) var fullLoads = 0

    init(reread: WarmValidationPublicationTests.Reread) {
        let date = Date(timeIntervalSince1970: 1_000)
        let first = PhotoItem(
            uid: .init(volumeID: "fixture", nodeID: "first"), captureTime: date, mediaType: "image/jpeg")
        let second = PhotoItem(
            uid: .init(volumeID: "fixture", nodeID: "second"), captureTime: date, mediaType: "image/jpeg")
        savedItems = [first, second]
        switch reread {
        case .same:
            rereadItems = savedItems
        case .mediaTypeChanged:
            rereadItems = [
                PhotoItem(uid: first.uid, captureTime: date, mediaType: "video/quicktime", tags: [.videos]), second,
            ]
        case .orderChanged:
            rereadItems = [
                PhotoItem(
                    uid: second.uid, captureTime: date, mediaType: second.mediaType,
                    timelineOrder: .init(exactCaptureTime: date.addingTimeInterval(0.1))),
                PhotoItem(
                    uid: first.uid, captureTime: date, mediaType: first.mediaType,
                    timelineOrder: .init(exactCaptureTime: date.addingTimeInterval(0.9))),
            ]
        }
    }

    func cachedTimelineSnapshot() async -> CachedTimelineSnapshot? {
        cachedReads += 1
        return CachedTimelineSnapshot(
            sections: [section(cachedReads == 1 ? savedItems : rereadItems)],
            validationToken: InventoryValidationEnvelope.token(for: "a"))
    }

    func launchValidationToken(for snapshot: CachedTimelineSnapshot) async throws -> String {
        InventoryValidationEnvelope.token(for: "a")
    }

    func libraryChangeToken() async throws -> String { "a#media=1#order=1" }

    func loadTimeline() async throws -> [TimelineSection] { try await loadTimelineSnapshot().sections }

    func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
        fullLoads += 1
        return TimelineLoadSnapshot(sections: [section(rereadItems)], validationToken: "a#media=1#order=1")
    }

    private func section(_ items: [PhotoItem]) -> TimelineSection {
        TimelineSection(id: "all", date: items[0].captureTime, title: "", items: items)
    }
}
