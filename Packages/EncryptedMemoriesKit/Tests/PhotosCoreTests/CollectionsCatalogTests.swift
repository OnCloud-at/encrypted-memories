import PhotosCore
import Testing

struct CollectionsCatalogTests {
    @Test func everyRouteAppearsOnceInTheSharedOrderAndASectionWithoutContentIsAbsent() {
        var catalog = CollectionsCatalog(
            showsAlbums: true, showsSharedAlbums: true, duplicateCount: 3, showsLibrary: true, showsMap: true)
        #expect(catalog.sections == CollectionsSection.allCases)
        #expect(
            catalog.sections.flatMap(catalog.routes) == [.all, .tag(.favorites), .map]
                + PhotoTag.allCases.filter { $0 != .favorites }.map(PhotoFilter.tag) + [.duplicates, .trash])
        #expect(catalog.badge(for: .duplicates) == 3)

        catalog = CollectionsCatalog(showsAlbums: false, showsSharedAlbums: false, duplicateCount: nil)
        #expect(catalog.sections == [.top, .mediaTypes, .utilities])
        #expect(catalog.routes(in: .top) == [.tag(.favorites)])
        #expect(catalog.routes(in: .utilities) == [.trash])
    }
}
