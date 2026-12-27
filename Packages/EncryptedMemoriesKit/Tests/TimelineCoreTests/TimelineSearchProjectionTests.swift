import Foundation
import PhotosCore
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

            let person = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "receipt", context: .init(),
                semanticMatches: PhotoSearchMatches(rankedUIDs: [items[0].uid, items[1].uid]),
                requiredUIDs: [items[0].uid], filtersPeople: true)
            let scoped = TimelineSearchProjection(key: person, sections: sample)
            #expect(scoped.snapshot.items.map(\.uid) == [items[0].uid])
            let revoked = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "receipt", context: .init(),
                semanticMatches: person.semanticMatches, requiredUIDs: [], filtersPeople: true, peopleRevoked: true)
            #expect(scoped.retained(for: revoked).snapshot.isEmpty)
            #expect(scoped.retained(for: newestKey).snapshot.isEmpty)
            let replacementAccess = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "receipt", context: .init(),
                semanticMatches: person.semanticMatches, requiredUIDs: [items[1].uid], filtersPeople: true,
                peopleAccess: [UUID()])
            #expect(scoped.retained(for: replacementAccess).snapshot.isEmpty)

            let collection = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil,
                filtersPeople: true, collectionUIDs: [items[0].uid, items[1].uid])
            let shown = TimelineSearchProjection(key: collection, sections: sample)
            let growing = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil,
                filtersPeople: true, collectionUIDs: Set(sample.flatMap(\.items).map(\.uid)))
            #expect(shown.retained(for: growing) === shown)
            let shrinking = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil,
                filtersPeople: true, collectionUIDs: [items[0].uid])
            #expect(shown.retained(for: shrinking) === shown)
            let replacement = TimelineSearchProjection(key: shrinking, sections: sample)
            #expect(replacement.snapshot.items.map(\.uid) == [items[0].uid])
            let unknown = TimelineSearchProjectionKey(
                sourceRevision: 1, query: "", context: .init(), semanticMatches: nil, filtersPeople: true)
            #expect(shown.retained(for: unknown) === shown)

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
