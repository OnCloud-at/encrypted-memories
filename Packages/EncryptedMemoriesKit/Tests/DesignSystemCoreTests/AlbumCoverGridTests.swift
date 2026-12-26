import DesignSystemCore
import SwiftUI
import Testing

struct AlbumCoverGridTests {
    /// Width in points, columns, covers in Collections: a phone, a small tablet window, a wide window.
    @Test(arguments: [(0, 2, 4), (362, 2, 4), (760, 4, 4), (1180, 6, 6), (2000, 6, 6)])
    func theWidthAloneDecidesAnEvenCount(width: Int, columns: Int, covers: Int) {
        let grid = AlbumCoverGrid(width: CGFloat(width))
        #expect(grid.columns == columns)
        #expect(grid.coversInCollections == covers)
        #expect(grid.buttonsInCollections(at: .xxxLarge) == columns * 3)
        #expect(grid.buttonsInCollections(at: .accessibility1) == 3, "one column for the largest text")
    }

    /// The fold lies right of the middle, because the bars take space on one side only.
    @Test func noCellLiesOnTheFold() throws {
        // The grid covers 20 to 860 of the container, and the fold 460 to 480.
        let grid = AlbumCoverGrid(width: 880, fold: 460...480)
        for equal in [true, false] {
            let cells = try #require(grid.cells(columns: 4, spacing: 10, equal: equal, in: 20...860))
            #expect(cells.leading == (equal ? 185 : 215))
            #expect(cells.trailing == 185)
            #expect(2 * cells.leading + 10 + cells.middleGap == 460, "the third cell starts behind the fold")
        }
        let single = try #require(grid.cells(columns: 1, spacing: 10, equal: false, in: 20...860))
        #expect(single.leading == 440, "a single cell ends at the fold")
    }
}
