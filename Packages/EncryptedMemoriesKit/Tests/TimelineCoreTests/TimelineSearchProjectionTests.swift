import Foundation
import PhotosCore
import Testing

@testable import TimelineCore

@Suite struct TimelineSearchProjectionTests {
    #if DEBUG
        @Test func coordinatorDropsSupersededLargeLibraryResult() async throws {
            let items = (0..<30_000).map { item("item-\($0)", seconds: Double($0)) }
            let sections = [section(items)]
            let gate = ProjectionGate()
            defer { gate.release() }
            let coordinator = TimelineSearchProjectionCoordinator(beforeProjection: { await gate.wait() })
            let staleKey = TimelineSearchProjectionKey(
                sourceRevision: 1,
                query: "does-not-exist",
                context: TimelineSearchContext(),
                semanticMatches: nil
            )
            let newestKey = TimelineSearchProjectionKey(
                sourceRevision: 1,
                query: "item-29999",
                context: TimelineSearchContext(),
                semanticMatches: nil
            )

            let byName = TimelineSearchProjectionKey(
                sourceRevision: 1, query: newestKey.query, context: TimelineSearchContext(),
                semanticMatches: nil, nameOnlyMatches: [items[0].uid])
            let named = TimelineSearchProjection(key: byName, sections: [section([items[0], items[29999]])])
            #expect(named.retained(for: byName).presentationItems.count == 2)
            #expect(named.retained(for: newestKey).presentationItems.map { $0.uid } == [items[29999].uid])

            let staleTask = Task { await coordinator.resolve(sections: sections, key: staleKey) }
            let deadline = ContinuousClock.now + .seconds(5)
            while !gate.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            try #require(gate.hasEntered, "the stale request must own a pending projection before replacement")
            let newest = await coordinator.resolve(sections: sections, key: newestKey)
            gate.release()
            let stale = await staleTask.value

            #expect(stale == nil)
            #expect(newest?.key == newestKey)
            #expect(newest?.snapshot.items.map(\.uid.nodeID) == ["item-29999"])
        }
    #endif

    private final class ProjectionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?
        var hasEntered: Bool { lock.withLock { entered } }

        func wait() async {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if entered || released { return true }
                    entered = true
                    self.continuation = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        func release() {
            let waiting = lock.withLock {
                released = true
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume()
        }
    }

    @Test func rawMIMEFamilyMatchesEveryFragmentAndRejectsJPEG() {
        for fragment in [
            "raw", "dng", "x-canon-cr2", "x-canon-cr3", "x-nikon-nef", "x-sony-arw", "x-panasonic-rw2", "x-fuji-raf",
        ] {
            #expect(TimelineRawMediaType.matches("image/\(fragment)"))
        }
        #expect(!TimelineRawMediaType.matches("image/jpeg"))
    }

    @Test func thumbnailBadgeShowsRAWForAnUntaggedCR2AndNotForJPEG() {
        let cr2 = item("cr2", seconds: 1, mediaType: "image/x-canon-cr2")
        let jpeg = item("jpeg", seconds: 2)
        #expect(TimelineThumbnailOverlayPolicy.overlay(for: cr2).showsRAW)
        #expect(!TimelineThumbnailOverlayPolicy.overlay(for: jpeg).showsRAW)
    }

    @Test func refinementStacksFavoritesAndVideoWithAndSemantics() {
        let favoriteVideo = item("favorite-video", seconds: 1, mediaType: "video/quicktime")
        let favoritePhoto = item("favorite-photo", seconds: 2)
        let plainVideo = item("plain-video", seconds: 3, mediaType: "video/quicktime")
        let key = TimelineSearchProjectionKey(
            sourceRevision: 1,
            query: "",
            context: TimelineSearchContext(favoriteUIDs: [favoriteVideo.uid, favoritePhoto.uid]),
            semanticMatches: nil,
            refinement: TimelineRefinement(favoritesOnly: true, mediaKinds: [.video])
        )

        let projection = TimelineSearchProjection(
            key: key,
            sections: [section([favoriteVideo, favoritePhoto, plainVideo])]
        )

        #expect(projection.snapshot.items.map(\.uid) == [favoriteVideo.uid])
    }

    private func item(
        _ id: String,
        seconds: Double,
        mediaType: String = "image/jpeg",
        tags: Set<PhotoTag> = []
    ) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: id),
            captureTime: Date(timeIntervalSince1970: seconds),
            mediaType: mediaType,
            tags: tags
        )
    }

    private func section(_ items: [PhotoItem]) -> TimelineSection {
        TimelineSection(id: "library", date: .distantPast, title: "", items: items)
    }
}
