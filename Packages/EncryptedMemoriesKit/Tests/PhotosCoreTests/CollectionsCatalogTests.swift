import PhotosCore
import Testing

struct CollectionsCatalogTests {
    @Test func everyRouteAppearsOnceInTheSharedOrderAndASectionWithoutContentIsAbsent() {
        func sparse(offersSmartSearch: Bool) -> CollectionsCatalog {
            CollectionsCatalog(
                showsAlbums: false, showsSharedAlbums: false, smartCollections: [],
                offersSmartSearch: offersSmartSearch, duplicateCount: nil)
        }
        var catalog = CollectionsCatalog(
            showsAlbums: true, showsSharedAlbums: true, smartCollections: SmartCollectionID.allCases,
            offersSmartSearch: false, duplicateCount: 3, showsPeople: true, showsLibrary: true, showsMap: true)
        #expect(catalog.sections == CollectionsSection.allCases)
        #expect(
            catalog.sections.flatMap(catalog.routes) == [.all, .tag(.favorites), .people, .map]
                + SmartCollectionID.allCases.map(PhotoFilter.smartCollection)
                + PhotoTag.allCases.filter { $0 != .favorites }.map(PhotoFilter.tag) + [.duplicates, .trash])
        #expect(!PhotoFilter.people.hasTimeline && PhotoFilter.person(1).hasTimeline)
        #expect(PhotoFilter.people.needsSmartSearch && PhotoFilter.person(1).needsSmartSearch)
        #expect(catalog.badge(for: .duplicates) == 3)

        catalog = sparse(offersSmartSearch: false)
        #expect(catalog.sections == [.top, .mediaTypes, .utilities])
        #expect(catalog.routes(in: .top) == [.tag(.favorites)])
        #expect(catalog.routes(in: .utilities) == [.trash])

        // Smart Search that is off keeps its section for the row that leads to the setting.
        catalog = sparse(offersSmartSearch: true)
        #expect(catalog.sections == [.top, .smartCollections, .mediaTypes, .utilities])
        #expect(catalog.routes(in: .smartCollections).isEmpty)
    }
}
