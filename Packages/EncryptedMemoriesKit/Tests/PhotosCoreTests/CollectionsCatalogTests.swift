import PhotosCore
import Testing

struct CollectionsCatalogTests {
    @Test func everyBuiltInRouteAppearsOnceInTheSharedOrder() {
        let catalog = CollectionsCatalog(showsAlbums: true, showsSharedAlbums: true, canMergeDuplicates: true)
        #expect(catalog.sections == [.top, .albums, .sharedWithMe, .mediaTypes, .utilities])
        #expect(
            catalog.sections.flatMap(catalog.routes) == PhotoTag.allCases.map(PhotoFilter.tag) + [.duplicates, .trash])
    }

    @Test func aSectionWithoutContentIsAbsentAndTheListIsNeverEmpty() {
        let catalog = CollectionsCatalog(showsAlbums: false, showsSharedAlbums: false, canMergeDuplicates: false)
        #expect(catalog.sections == [.top, .mediaTypes, .utilities])
        #expect(catalog.routes(in: .utilities) == [.trash])
    }
}
