import DesignSystemCore
import SwiftUI

/// How many album covers fit side by side, and how many buttons. The width alone decides, never the device.
public struct AlbumCoverGrid: Equatable, Sendable {
    /// An even count, so that a narrow window shows two covers and a wide one four or six.
    public let columns: Int
    /// Where the fold of a partly open iPhone Duo runs down through the scrolling container.
    private let fold: ClosedRange<CGFloat>?

    /// Window width for each cover, with the margins.
    private static let widthForEachCover: CGFloat = 150
    /// The most rows of buttons in a section that grows with the account. Its own page shows the rest.
    private static let buttonRows = 3

    public init(width: CGFloat, fold: ClosedRange<CGFloat>? = nil) {
        self.fold = fold
        let fitting = Int(max(0, width) / Self.widthForEachCover)
        columns = min(max(fitting / 2 * 2, 2), 6)
    }

    /// Collections shows two rows of two covers, or one row of a wide grid. The Albums screen shows the rest.
    public var coversInCollections: Int { max(columns, 4) }

    /// Buttons share the columns of the covers. The largest text needs the whole width.
    public func buttonColumns(at textSize: DynamicTypeSize) -> Int { textSize.isAccessibilitySize ? 1 : columns }

    public func buttonsInCollections(at textSize: DynamicTypeSize) -> Int {
        buttonColumns(at: textSize) * Self.buttonRows
    }

    /// Cells that leave the fold free, for a grid that covers `span` of the scrolling container. Nil without a fold.
    /// One column becomes one on each side. Equal cells take the size of the narrower side.
    public func cells(
        columns: Int, spacing: CGFloat, equal: Bool, in span: ClosedRange<CGFloat>
    ) -> (leading: CGFloat, trailing: CGFloat, middleGap: CGFloat)? {
        guard let fold else { return nil }
        let half = CGFloat(max(columns / 2, 1))
        let gaps = (half - 1) * spacing
        var leading = (fold.lowerBound - span.lowerBound - gaps) / half
        var trailing = (span.upperBound - fold.upperBound - gaps) / half
        guard min(leading, trailing) > 0 else { return nil }
        if equal {
            leading = min(leading, trailing)
            trailing = leading
        }
        return (leading, trailing, fold.upperBound - span.lowerBound - half * leading - gaps)
    }
}

public extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
    /// The container that `measuresAlbumCovers` measures.
    static var albumCovers: NamedCoordinateSpace { .named("albumCovers") }
}

public extension View {
    /// Keeps `grid` right for this view, which is the scrolling container of the covers. The container reads the fold,
    /// because a grid inside it can be partly out of view.
    func measuresAlbumCovers(_ grid: Binding<AlbumCoverGrid>) -> some View {
        onGeometryChange(for: AlbumCoverGrid.self) {
            AlbumCoverGrid(
                width: $0.size.width, fold: $0.activeDivisions.verticalFold.map { $0.minX...$0.maxX })
        } action: {
            grid.wrappedValue = $0
        }
        .coordinateSpace(.albumCovers)
    }
}
