import Foundation
import PhotosCore
import SQLiteTestSupport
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

    @MainActor @Test func thumbnailBadgesResolveDurationForTheCurrentViewport() async throws {
        let cr2 = item("cr2", seconds: 1, mediaType: "image/x-canon-cr2")
        let jpeg = item("jpeg", seconds: 2)
        let videos = ["first", "second", "left", "current"].map {
            item($0, seconds: 3, mediaType: "video/quicktime")
        }
        let resolver = TimelineThumbnailOverlayResolver(items: [cr2, jpeg] + videos, settleDelay: .zero)
        #expect(resolver.overlay(for: cr2.uid).showsRAW)
        #expect(!resolver.overlay(for: jpeg.uid).showsRAW)

        let first = AsyncTestSignal()
        let second = AsyncTestSignal()
        let releaseFirst = AsyncTestSignal()
        let releaseSecond = AsyncTestSignal()
        let current = AsyncTestSignal()
        let revisited = AsyncTestSignal()
        let metadata = ViewportMetadata { uid in
            switch uid.nodeID {
            case "first":
                first.fire()
                await releaseFirst.wait()
            case "second":
                second.fire()
                await releaseSecond.wait()
            default: return PhotoMetadata(durationSeconds: 30)
            }
            return PhotoMetadata(durationSeconds: 10)
        }
        defer {
            releaseFirst.fire()
            releaseSecond.fire()
        }
        resolver.onChange = {
            if resolver.overlay(for: videos[3].uid).durationText != nil { current.fire() }
            if resolver.overlay(for: videos[2].uid).durationText != nil { revisited.fire() }
        }
        defer { resolver.onChange = nil }
        resolver.noteVisible(videos.prefix(3).map(\.uid), metadataProvider: metadata)
        try #require(await first.wait(limit: AsyncTestSignal.hangLimit))
        try #require(await second.wait(limit: AsyncTestSignal.hangLimit))
        resolver.noteVisible([], metadataProvider: metadata)
        releaseFirst.fire()

        resolver.noteVisible([videos[3].uid], metadataProvider: metadata)
        try #require(await current.wait(limit: AsyncTestSignal.hangLimit))
        #expect(resolver.overlay(for: videos[3].uid).durationText == "0:30")
        #expect(resolver.overlay(for: videos[2].uid).durationText == nil)

        resolver.noteVisible([videos[2].uid], metadataProvider: metadata)
        try #require(await revisited.wait(limit: AsyncTestSignal.hangLimit))
        #expect(resolver.overlay(for: videos[2].uid).durationText == "0:30")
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

private struct ViewportMetadata: PhotoMetadataProvider {
    let response: @Sendable (PhotoUID) async -> PhotoMetadata

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata { await response(uid) }
}
