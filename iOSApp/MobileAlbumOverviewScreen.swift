import AlbumCore
import AlbumsFeature
import DesignSystemCore
import PhotosCore
import SwiftUI

/// Every album of the account as covers, or every album shared with it as buttons. Collections opens it when it does
/// not show all of them.
struct MobileAlbumOverviewScreen: View {
    @Environment(MobileLibraryModel.self) private var model
    let route: PhotoFilter
    @State private var grid = AlbumCoverGrid(width: 0)
    let open: (PhotoFilter) -> Void

    var body: some View {
        ScrollView {
            Group {
                if route == .albums {
                    MobileAlbumCovers(albums: model.albumActions?.albums ?? [], grid: grid, open: open)
                } else if let coordinator = model.albumActions {
                    MobileSharedAlbumButtons(
                        coordinator: coordinator, albums: coordinator.sharedAlbums, grid: grid, open: open)
                }
            }
            .padding()
        }
        .measuresAlbumCovers($grid)
        .refreshable {
            if route == .albums {
                await model.albumActions?.refresh()
            } else {
                await model.albumActions?.refreshSharedAlbums()
            }
        }
        .background(route == .albums ? ProtonColor.backgroundNorm : ProtonColor.groupedBackground)
        .albumActionFailureAlert(model.albumActions)
        .mobileNavigationTitle(route.title)
    }
}

/// Cells in columns. On a partly open iPhone Duo the middle gap lies over the fold.
struct MobileCollectionsGrid<Content: View>: View {
    let grid: AlbumCoverGrid
    let columns: Int
    var spacing: CGFloat = 8
    var rowSpacing: CGFloat = 8
    var equalCells = false
    @ViewBuilder let content: Content
    @State private var span: ClosedRange<CGFloat>?

    private var items: [GridItem] {
        guard let span, let cells = grid.cells(columns: columns, spacing: spacing, equal: equalCells, in: span) else {
            return Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: columns)
        }
        let half = max(columns / 2, 1)
        return (1...2 * half).map {
            GridItem(
                .fixed($0 > half ? cells.trailing : cells.leading), spacing: $0 == half ? cells.middleGap : spacing,
                alignment: .top)
        }
    }

    var body: some View {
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

/// Album covers in columns. Each cover is a button of its own.
struct MobileAlbumCovers: View {
    @Environment(MobileLibraryModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let albums: [AlbumSummary]
    let grid: AlbumCoverGrid
    let open: (PhotoFilter) -> Void

    var body: some View {
        MobileCollectionsGrid(grid: grid, columns: grid.columns, spacing: 12, rowSpacing: 16, equalCells: true) {
            ForEach(albums) { album in
                Button {
                    open(.album(id: album.id, title: album.title))
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        AlbumCover(
                            uid: album.coverPhotoUID, fallbackSystemImage: "rectangle.stack.fill",
                            tint: ProtonColor.primary, cornerRadius: 12, feed: model.thumbnailFeed?.feedCore,
                            revision: model.sourceAnalysisRevision
                        )
                        .aspectRatio(1, contentMode: .fit)
                        .padding(.bottom, 4)
                        Text(album.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ProtonColor.textNorm)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        Text(L10n.string("albums.photo_count \(album.photoCount)"))
                            .font(.caption)
                            .foregroundStyle(ProtonColor.textWeak)
                    }
                    .multilineTextAlignment(.leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("collections.album.\(album.id)")
            }
        }
    }
}
