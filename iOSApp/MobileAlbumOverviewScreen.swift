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

/// Album covers in columns. Each cover is a button of its own.
struct MobileAlbumCovers: View {
    @Environment(MobileLibraryModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let albums: [AlbumSummary]
    let grid: AlbumCoverGrid
    let open: (PhotoFilter) -> Void

    var body: some View {
        CollectionsGrid(grid: grid, columns: grid.columns, spacing: 12, rowSpacing: 16, equalCells: true) {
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
