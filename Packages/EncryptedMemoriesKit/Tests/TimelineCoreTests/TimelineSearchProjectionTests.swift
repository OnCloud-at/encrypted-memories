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

            let ordinary = PhotoSearchMatches(rankedUIDs: [items[1].uid])
            let matches = ordinary.including(people: [items[0].uid, items[1].uid])
            #expect(matches.hasNameOnly)
            #expect(!ordinary.including(people: [items[1].uid]).hasNameOnly)
            #expect(matches.rankedUIDs == [items[0].uid, items[1].uid])
            let byName = TimelineSearchProjectionKey(
                sourceRevision: 1, query: newestKey.query, context: TimelineSearchContext(),
                semanticMatches: matches)
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            let coordinator = TimelineSearchProjectionCoordinator { key in
                guard key == staleKey else { return }
                started.continuation.finish()
                for await _ in release.stream {}
            }
            let sample = [section([items[0], items[1], items[29999]])]
            let named = try #require(await coordinator.resolve(sections: sample, key: byName))
            let staleTask = Task { await coordinator.resolve(sections: sections, key: staleKey) }
            for await _ in started.stream {}

            #expect(named.retained(for: byName) === named)
            #expect(named.presentationItems.count == 3)
            let retained = named.retained(for: newestKey)
            #expect(retained.presentationItems.map { $0.uid } == [items[29999].uid, items[1].uid])
            #expect(named.revision != retained.revision)
            #expect(named.revision % 4 == 1 && retained.revision % 4 == 1)
            #expect(retained.retained(for: staleKey) === retained)
            let refreshed = TimelineSearchProjectionKey(
                sourceRevision: 1, query: newestKey.query, context: TimelineSearchContext(),
                semanticMatches: ordinary.including(people: [items[0].uid, items[1].uid]))
            #expect(byName != refreshed, "Each independently resolved query has its own revision")

            let collection = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil,
                personID: 1, collectionUIDs: [items[0].uid, items[1].uid])
            let shown = TimelineSearchProjection(key: collection, sections: sample)
            let growing = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil,
                personID: 1, collectionUIDs: Set(sample.flatMap(\.items).map(\.uid)))
            #expect(shown.retained(for: growing) === shown)
            let shrinking = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil,
                personID: 1, collectionUIDs: [items[0].uid])
            #expect(shown.retained(for: shrinking) === shown)
            let replacement = TimelineSearchProjection(key: shrinking, sections: sample)
            #expect(replacement.snapshot.items.map(\.uid) == [items[0].uid])
            let selected: Set = [items[0].uid, items[1].uid]
            let refined = TimelineSearchProjection(
                key: .init(
                    sourceRevision: 1, query: "", context: .init(favoriteUIDs: [items[0].uid]), semanticMatches: nil,
                    refinement: .init(favoritesOnly: true), requiredUIDs: selected, personID: 1),
                sections: sample)
            #expect(TimelineSnapshot.retainedSelection(selected, in: refined.snapshot) == [items[0].uid])
            let unknown = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil, personID: 1)
            #expect(shown.retained(for: unknown) === shown)
            let revoked = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil,
                personID: 1, personRevoked: true)
            #expect(shown.retained(for: revoked).snapshot.isEmpty)
            let anotherPerson = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil,
                personID: 2, collectionUIDs: [items[1].uid])
            #expect(shown.retained(for: anotherPerson).snapshot.isEmpty)
            #expect(shown.retained(for: newestKey).snapshot.isEmpty)

            let newest = await coordinator.resolve(sections: sections, key: newestKey)
            release.continuation.finish()
            let stale = await staleTask.value

            #expect(stale == nil)
            #expect(newest?.key == newestKey)
            #expect(newest?.revision != retained.revision && newest?.revision != named.revision)
            #expect(newest?.snapshot.items.map(\.uid.nodeID) == ["item-29999"])
        }
    #endif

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

    @Test func onlyACompletedResultCanRemoveSelectedPhotos() {
        let visible = item("visible", seconds: 1)
        let hidden = item("hidden", seconds: 2)
        let selected: Set<PhotoUID> = [visible.uid, hidden.uid]
        let result = TimelineSnapshot(orderedItems: [visible])

        #expect(TimelineSnapshot.retainedSelection(selected, in: nil) == selected)
        #expect(TimelineSnapshot.retainedSelection(selected, in: result) == [visible.uid])
        #expect(TimelineSnapshot.retainedSelection(selected, in: TimelineSnapshot()).isEmpty)

        let names = PhotoNameIndex(names: [visible.uid: "Strand.jpg", hidden.uid: "Wald.jpg"], revision: 1)
        let smartCollection = TimelineSearchProjectionKey(
            sourceRevision: 1, query: "", context: .init(activeFilter: .all), semanticMatches: nil,
            collectionUIDs: [visible.uid])
        let albumSearch = TimelineSearchProjectionKey(
            sourceRevision: 1, query: "Strand.jpg",
            context: .init(activeFilter: .album(id: "album", title: "Album"), photoNames: names),
            semanticMatches: nil)
        for key in [smartCollection, albumSearch] {
            let shown = TimelineSearchProjection(key: key, sections: [section([visible, hidden])]).snapshot
            #expect(shown.items.map(\.uid) == [visible.uid])
            #expect(PhotoDeletionPolicy.allows([visible.uid], shown: { shown.index(of: $0) != nil }))
            #expect(!PhotoDeletionPolicy.allows(selected, shown: { shown.index(of: $0) != nil }))
        }
        #expect(!PhotoDeletionPolicy.allows([visible.uid], shown: { _ in false }))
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
