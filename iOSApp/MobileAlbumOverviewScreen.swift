import AlbumCore
import AlbumsFeature
import DesignSystemCore
import PhotosCore
import SwiftUI

/// Every album of the account as covers. Collections opens it when it does not show all of them.
struct MobileAlbumOverviewScreen: View {
    @Environment(MobileLibraryModel.self) private var model
    @State private var grid = AlbumCoverGrid(width: 0)
    let open: (PhotoFilter) -> Void

    var body: some View {
        ScrollView {
            MobileAlbumCovers(albums: model.albumActions?.albums ?? [], columns: grid.columns, open: open)
                .onGeometryChange(for: AlbumCoverGrid.self) {
                    AlbumCoverGrid(width: $0.size.width)
                } action: {
                    grid = $0
                }
                .padding()
        }
        .background(ProtonColor.backgroundNorm)
        .mobileNavigationTitle(PhotoFilter.albums.title)
    }
}

/// Album covers in columns. Each cover is a button of its own, also inside one list row, where one link would react to
/// a tap anywhere in the row.
struct MobileAlbumCovers: View {
    @Environment(MobileLibraryModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let albums: [AlbumSummary]
    let columns: Int
    let open: (PhotoFilter) -> Void

    var body: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: columns), spacing: 16
        ) {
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
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                        Text(L10n.string("albums.photo_count \(album.photoCount)"))
                            .font(.caption)
                            .foregroundStyle(ProtonColor.textWeak)
                    }
                    .multilineTextAlignment(.leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
