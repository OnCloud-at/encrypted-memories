import AlbumsFeature
import CoreGraphics
import Testing

struct AlbumCoverGridTests {
    /// Width in points, columns, covers in Collections: a phone, a small tablet window, a wide window.
    @Test(arguments: [(0, 2, 4), (362, 2, 4), (760, 4, 4), (1180, 6, 6), (2000, 6, 6)])
    func theWidthAloneDecidesAnEvenCount(width: Int, columns: Int, covers: Int) {
        let grid = AlbumCoverGrid(width: CGFloat(width))
        #expect(grid.columns == columns)
        #expect(grid.coversInCollections == covers)
    }
}
