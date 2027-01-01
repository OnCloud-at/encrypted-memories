import SwiftUI

/// How many album covers fit side by side, and how many buttons. The width alone decides, never the device.
public struct AlbumCoverGrid: Equatable, Sendable {
    /// An even count, so that a narrow window shows two covers and a wide one four or six.
    public let columns: Int
    public let width: CGFloat
    /// Where the fold of a partly open iPhone Duo runs down through the scrolling container.
    private let fold: ClosedRange<CGFloat>?

    /// Window width for each cover, with the margins.
    private static let widthForEachCover: CGFloat = 150
    /// The most rows of buttons in a section that grows with the account. Its own page shows the rest.
    private static let buttonRows = 3

    public init(width: CGFloat, fold: ClosedRange<CGFloat>? = nil) {
        self.fold = fold
        self.width = width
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

/// Cells in columns. On a partly open iPhone Duo the middle gap lies over the fold.
public struct CollectionsGrid<Content: View>: View {
    let grid: AlbumCoverGrid
    let columns: Int
    var spacing: CGFloat = 8
    var rowSpacing: CGFloat = 8
    var equalCells = false
    let columnsAtFold: Int?
    let keepsOneColumnAtFold: Bool
    @ViewBuilder let content: Content
    @State private var span: ClosedRange<CGFloat>?

    public init(
        grid: AlbumCoverGrid, columns: Int, spacing: CGFloat = 8, rowSpacing: CGFloat = 8, equalCells: Bool = false,
        columnsAtFold: Int? = nil, keepsOneColumnAtFold: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.grid = grid
        self.columns = columns
        self.spacing = spacing
        self.rowSpacing = rowSpacing
        self.equalCells = equalCells
        self.columnsAtFold = columnsAtFold
        self.keepsOneColumnAtFold = keepsOneColumnAtFold
        self.content = content()
    }

    private var items: [GridItem] {
        let splitColumns = columnsAtFold ?? columns
        guard let span, let cells = grid.cells(columns: splitColumns, spacing: spacing, equal: equalCells, in: span)
        else {
            return Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: columns)
        }
        if columns == 1, keepsOneColumnAtFold {
            return [GridItem(.fixed(cells.leading), alignment: .top)]
        }
        let half = max(splitColumns / 2, 1)
        return (1...2 * half).map {
            GridItem(
                .fixed($0 > half ? cells.trailing : cells.leading), spacing: $0 == half ? cells.middleGap : spacing,
                alignment: .top)
        }
    }

    public var body: some View {
        LazyVGrid(columns: items, spacing: rowSpacing) { content }
            // Without the minimum, rounded columns can widen the span that they are computed from.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: ClosedRange<CGFloat>.self) {
                let frame = $0.frame(in: .albumCovers)
                return frame.minX...frame.maxX
            } action: {
                span = $0
            }
    }
}

public struct CollectionsHeader<Accessory: View>: View {
    private let identifier: String?
    private let title: String
    private let info: InfoButton?
    private let accessory: Accessory
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(
        _ title: String, identifier: String? = nil, info: InfoButton? = nil, @ViewBuilder accessory: () -> Accessory
    ) {
        self.identifier = identifier
        self.title = title
        self.info = info
        self.accessory = accessory()
    }

    public var body: some View {
        // Large text needs the whole width for each of the two.
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        layout {
            HStack(spacing: 6) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(ProtonColor.textWeak)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(identifier ?? "")
                info.headerTouchTarget()
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            accessory
        }
        .padding(.horizontal, 4)
    }
}

public extension View {
    /// A full touch target without a taller header.
    func headerTouchTarget() -> some View {
        padding(.vertical, 12).contentShape(.rect).padding(.vertical, -12)
    }
}

#if os(iOS)
    public extension View {
        /// The card of a section whose content brings none.
        func collectionsCard() -> some View {
            padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ProtonColor.groupedCard, in: .rect(cornerRadius: 26))
        }
    }
#endif
