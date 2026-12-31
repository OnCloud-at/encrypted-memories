import Foundation
import PhotosCore
import Synchronization
import Testing

@testable import TimelineCore

@Suite struct TimelineFileNameSearchTests {
    private let named = PhotoItem(
        uid: PhotoUID(volumeID: "v", nodeID: "kx"), captureTime: Date(timeIntervalSince1970: 10),
        mediaType: "image/heic")
    private let renamed = PhotoItem(
        uid: PhotoUID(volumeID: "v", nodeID: "ky"), captureTime: Date(timeIntervalSince1970: 20),
        mediaType: "image/jpeg")
    private let unnamed = PhotoItem(
        uid: PhotoUID(volumeID: "v", nodeID: "kz"), captureTime: Date(timeIntervalSince1970: 30),
        mediaType: "image/jpeg")

    private var names: PhotoNameIndex {
        PhotoNameIndex(names: [named.uid: "IMG_3350.HEIC", renamed.uid: "Ärger am Strand.jpg"], revision: 1)
    }

    @Test(arguments: ["IMG_3350", "img_33", "3350", ".HEIC", "heic", "IMG_3350.HEIC", "img 3350"])
    func aNameOrPartOfItFindsThePhotoInAnyCase(query: String) {
        #expect(uids(query, names: names).contains(named.uid))
        #expect(!uids(query, names: names).contains(unnamed.uid))
    }

    /// A kind word inside a file name does not filter the named photo out: a JPEG named film_001.jpg is found.
    @Test(arguments: [
        ("film_001.jpg", "film_001"), ("film_001.jpg", "FILM_001.JPG"), ("raw_0001.jpg", "raw_0001"),
        ("video_2.jpg", "video"), ("herz.jpg", "herz.jpg"), ("Favorite 3.jpg", "favorite"),
    ])
    func aKindWordInTheNameFindsTheNamedPhoto(name: String, query: String) {
        let index = PhotoNameIndex(names: [renamed.uid: name], revision: 1)
        #expect(uids(query, names: index).contains(renamed.uid))
    }

    @Test func aKindWordStillFindsItsKindWithoutAName() {
        let video = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "kv"), captureTime: Date(timeIntervalSince1970: 40),
            mediaType: "video/quicktime")
        let found = TimelineSearch.filter(
            [section([named, video])], query: "film", context: TimelineSearchContext(photoNames: names)
        ).flatMap(\.items).map(\.uid)
        #expect(found == [video.uid])
    }

    @Test func diacriticsAndCaseFoldInTheName() {
        #expect(uids("arger", names: names) == [renamed.uid])
        #expect(uids("ÄRGER STRAND", names: names) == [renamed.uid])
    }

    @MainActor @Test func withoutNamesTheSameQueryFindsNothingByName() async {
        struct Backend: PhotoNameSearchProvider {
            let names: PhotoNameIndex
            func photoNameIndex() async -> PhotoNameIndex {
                if names.isEmpty { withUnsafeCurrentTask { $0?.cancel() } }
                return names
            }
            func endPhotoNameSearch() async { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let source = TimelineFileNameSearchSource()
        let backend = Backend(names: names)
        await source.load(forQuery: "3350", from: backend)
        #expect(uids("3350", names: source.index) == [named.uid])
        await Task { await source.load(forQuery: "next", from: Backend(names: .empty)) }.value
        #expect(source.isPending(for: "next"))
        #expect(uids("3350", names: source.index) == [named.uid])
        await Task { await source.load(forQuery: "", from: backend) }.value
        #expect(source.index == nil)
        #expect(!source.isPending(for: ""))
        #expect(uids("3350", names: source.index).isEmpty)
        #expect(uids("arger", names: source.index).isEmpty)
    }

    @Test func aRenamedPhotoIsFoundByItsNewNameOnly() {
        let before = PhotoNameIndex(names: [renamed.uid: "IMG_0001.JPG"], revision: 1)
        let after = PhotoNameIndex(names: [renamed.uid: "Strand.jpg"], revision: 2)
        #expect(uids("IMG_0001", names: before) == [renamed.uid])
        #expect(uids("IMG_0001", names: after).isEmpty)
        #expect(uids("strand", names: after) == [renamed.uid])
    }

    @Test func aRemovedNameNoLongerMatches() {
        let after = PhotoNameIndex(names: [renamed.uid: "Ärger am Strand.jpg"], revision: 2)
        #expect(uids("3350", names: after).isEmpty)
    }

    @Test func anEmptyNameMarksAnUnreadableNameAndNeverMatches() {
        let index = PhotoNameIndex(names: [named.uid: ""], revision: 1)
        #expect(index.isEmpty)
        #expect(index.normalizedName(of: named.uid) == nil)
    }

    /// A query that matches no name keeps today's result: the text and Smart Search union in date order.
    @Test func aQueryWithoutANameMatchKeepsTheResultOfToday() {
        for query in ["sunset", "1970", "photo", "favorites", "paris 2019"] {
            let semantic: Set<PhotoUID> = [unnamed.uid]
            let without = projection(query, names: nil, semantic: semantic)
            let with = projection(query, names: names, semantic: semantic)
            #expect(with.presentationItems == without.presentationItems, "query \(query)")
            #expect(with.sections.flatMap(\.items) == without.sections.flatMap(\.items), "query \(query)")
        }
    }

    @Test(arguments: [
        ("IMG_33", true), ("3350", true), (".HEIC", true), ("DSC01234", true), ("img_3350.heic", true),
        (" IMG_33 ", true), ("20190512_123456", true),
        ("sunset", false), ("paris 2019", false), ("IMG 3350", false), ("HEIC", false), ("", false),
        ("2019", false), ("5", false), ("12", false), ("2019-05", false), ("2019-05-01", false),
        ("1.5.2019", false), ("01.05.2019", false),
    ])
    func whichQueriesReadAsAFileName(query: String, expected: Bool) {
        #expect(TimelineSearchQuery.looksLikeFileName(query) == expected)
    }

    private func uids(_ query: String, names: PhotoNameIndex?) -> Set<PhotoUID> {
        Set(
            TimelineSearch.filter(
                [section([named, renamed, unnamed])], query: query,
                context: TimelineSearchContext(photoNames: names)
            ).flatMap(\.items).map(\.uid))
    }

    private func projection(
        _ query: String, names: PhotoNameIndex?, semantic: Set<PhotoUID>?, items: [PhotoItem]? = nil
    ) -> TimelineSearchProjection {
        TimelineSearchProjection(
            key: TimelineSearchProjectionKey(
                sourceRevision: 1, query: query, context: TimelineSearchContext(photoNames: names),
                semanticMatches: semantic.map { PhotoSearchMatches(rankedUIDs: Array($0)) }),
            sections: [section(items ?? [named, renamed, unnamed])])
    }

    private func section(_ items: [PhotoItem]) -> TimelineSection {
        TimelineSection(id: "library", date: .distantPast, title: "", items: items)
    }
}
