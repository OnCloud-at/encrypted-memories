import SwiftUI

/// How many album covers fit side by side. The width alone decides, never the device.
public struct AlbumCoverGrid: Equatable, Sendable {
    /// An even count, so that a narrow window shows two covers and a wide one four or six.
    public let columns: Int

    /// Window width for each cover, with the margins.
    private static let widthForEachCover: CGFloat = 150

    public init(width: CGFloat) {
        let fitting = Int(max(0, width) / Self.widthForEachCover)
        columns = min(max(fitting / 2 * 2, 2), 6)
    }

    /// Collections shows two rows of two covers, or one row of a wide grid. The Albums screen shows the rest.
    public var coversInCollections: Int { max(columns, 4) }
}

public extension View {
    /// Keeps `grid` right for the width of this view, which is the scrolling container of the covers.
    func measuresAlbumCovers(_ grid: Binding<AlbumCoverGrid>) -> some View {
        onGeometryChange(for: AlbumCoverGrid.self) {
            AlbumCoverGrid(width: $0.size.width)
        } action: {
            grid.wrappedValue = $0
        }
    }
}
