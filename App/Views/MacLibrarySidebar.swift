import AlbumCore
import AlbumsFeature
import AppKit
import DesignSystem
import DesignSystemCore
import MLSearchCore
import MLSearchFeature
import MediaCache
import PhotosCore
import SwiftUI
import TimelineFeature
import UniformTypeIdentifiers
import UploadCore

/// Collapsible left sidebar - a native macOS sidebar `List` (Liquid-Glass vibrant material, native
/// selection). Renders the shared `CollectionsCatalog`; each row selects its `PhotoFilter` route.
struct SidebarView: View {
    @AppStorage(AppSettingsKey.mapAndPlacesEnabled) private var mapAndPlacesEnabled =
        AppSettingsDefault.mapAndPlacesEnabled
    let coordinator: AlbumActionCoordinator
    /// Nil while the account cannot merge duplicates.
    let duplicates: ExactDuplicatesModel?
    let smartSearch: MLSmartSearchSnapshot?
    let thumbnailFeed: ThumbnailFeed
    let sourceAnalysisRevision: UInt64
    @Binding var selection: PhotoFilter
    @Binding var mediaTypesExpanded: Bool
    let onReselectMap: () -> Void
    let onRetryAlbums: () -> Void
    let onCreateAlbum: () -> Void
    let onOpenSmartSearchSettings: () -> Void
    /// Photos dragged from the grid onto an album.
    let onDropPhotos: (AlbumSummary, [PhotoUID]) -> Void
    @State private var pendingSharedAlbumLeave: SharedAlbumSummary?

    private var catalog: CollectionsCatalog {
        CollectionsCatalog(
            showsAlbums: coordinator.showsAlbumsSection,
            showsSharedAlbums: coordinator.showsSharedAlbumsSection,
            smartCollections: smartSearch?.smartCollections ?? [],
            offersSmartSearch: smartSearch?.canBeTurnedOn == true,
            duplicateCount: duplicates?.collectionBadge,
            showsLibrary: true,
            showsMap: mapAndPlacesEnabled)
    }

    var body: some View {
        List(selection: Binding(get: { selection }, set: { if let v = $0 { selection = v } })) {
            ForEach(catalog.sections, id: \.self) { section in
                if section == .mediaTypes, let title = section.title {
                    Section(title, isExpanded: $mediaTypesExpanded) {
                        sectionRows(section)
                    }
                } else {
                    Section {
                        sectionRows(section)
                    } header: {
                        if let title = section.title { header(title, of: section) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)  // let the within-window glass (and the grid behind it) show through
        .confirmationDialog(
            L10n.string("albums.leave_shared_title"),
            isPresented: Binding(
                get: { pendingSharedAlbumLeave != nil },
                set: { if !$0 { pendingSharedAlbumLeave = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.string("albums.leave_shared_action"), role: .destructive) {
                guard let album = pendingSharedAlbumLeave else { return }
                Task { _ = await coordinator.leaveSharedAlbum(album) }
                pendingSharedAlbumLeave = nil
            }
            Button(L10n.string("action.cancel"), role: .cancel) {
                pendingSharedAlbumLeave = nil
            }
        } message: {
            Text(L10n.string("albums.leave_shared_message"))
        }
    }

    @ViewBuilder private func sectionRows(_ section: CollectionsSection) -> some View {
        switch section {
        case .albums: albumRows
        case .sharedWithMe: sharedAlbumRows
        case .top, .smartCollections, .mediaTypes, .utilities:
            if section == .smartCollections, catalog.offersSmartSearch {
                Button(action: onOpenSmartSearchSettings) {
                    Label(L10n.string("smartcollections.smart_search_off"), systemImage: "sparkle.magnifyingglass")
                        // The sentence wraps; a sidebar row otherwise cuts it off.
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.tint)
                }
                .buttonStyle(.plain)
            }
            ForEach(catalog.routes(in: section), id: \.self, content: routeRow)
        }
    }

    private func routeRow(_ route: PhotoFilter) -> some View {
        let label = Label(route.title, systemImage: route.systemImage)
        return Group {
            if route == .map {
                label
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { onReselectMap() }, isEnabled: selection == .map)
            } else {
                label
            }
        }
        .badge(catalog.badge(for: route))
        .tag(route)
        .accessibilityIdentifier(route.entryIdentifier)
    }

    /// The Albums header holds the button that creates an album, next to the albums.
    private func header(_ title: String, of section: CollectionsSection) -> some View {
        HStack {
            Text(title)
            if section == .albums, coordinator.canCreate {
                Spacer()
                Button(action: onCreateAlbum) {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help(L10n.string("albums.create_title"))
                .accessibilityLabel(L10n.string("albums.create_title"))
            }
        }
    }

    @ViewBuilder private var albumRows: some View {
        if coordinator.showsAlbumLoadingPlaceholder || coordinator.isRetryingAlbumLoad {
            loadingRow(L10n.string("albums.loading"))
        } else if let failure = coordinator.loadFailure {
            albumFailureRow(
                failure, retryTitle: String(localized: "sidebar.albums_failed"), onRetry: onRetryAlbums)
        } else if coordinator.albums.isEmpty {
            Label("sidebar.no_albums", systemImage: "tray")
                .foregroundStyle(.secondary)
                .disabled(true)
        }
        ForEach(coordinator.albums) { album in
            OwnedAlbumSidebarRow(
                album: album,
                thumbnailFeed: thumbnailFeed,
                sourceAnalysisRevision: sourceAnalysisRevision
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .tag(PhotoFilter.album(id: album.id, title: album.title))
            .modifier(
                AlbumPhotoDropTarget(isEnabled: coordinator.canAddPhotos && !coordinator.isWorking) {
                    onDropPhotos(album, $0)
                })
        }
    }

    @ViewBuilder private var sharedAlbumRows: some View {
        if coordinator.showsSharedAlbumLoadingPlaceholder {
            loadingRow(L10n.string("collections.loading_shared_albums"))
        } else if let failure = coordinator.sharedLoadFailure, coordinator.sharedAlbums.isEmpty {
            albumFailureRow(failure, retryTitle: L10n.string("albums.shared_load_failed")) {
                Task { await coordinator.refreshSharedAlbums() }
            }
        }
        ForEach(coordinator.sharedAlbums) { album in
            SharedAlbumSidebarRow(
                album: album,
                presentation: coordinator.presentation(for: album),
                thumbnailFeed: thumbnailFeed,
                sourceAnalysisRevision: sourceAnalysisRevision
            )
            .tag(
                PhotoFilter.sharedAlbum(
                    volumeID: album.node.volumeID,
                    nodeID: album.node.nodeID,
                    title: album.title
                )
            )
            .contextMenu {
                if coordinator.canLeaveSharedAlbum {
                    Button(L10n.string("albums.leave_shared_action"), role: .destructive) {
                        pendingSharedAlbumLeave = album
                    }
                }
            }
        }
    }

    private func loadingRow(_ title: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: "arrow.trianglehead.2.clockwise").spinsWhileActive(true)
        }
        .foregroundStyle(.secondary)
        .disabled(true)
    }

    @ViewBuilder
    private func albumFailureRow(
        _ failure: AlbumFailurePresentation, retryTitle: String, onRetry: @escaping () -> Void
    ) -> some View {
        if failure.canRetry {
            Button(action: onRetry) {
                Label(retryTitle, systemImage: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .remoteFailure(.compact)
        } else {
            Text(failure.message)
                .foregroundStyle(.secondary)
        }
    }
}

private struct OwnedAlbumSidebarRow: View {
    let album: AlbumSummary
    let thumbnailFeed: ThumbnailFeed
    let sourceAnalysisRevision: UInt64

    var body: some View {
        Label {
            Text(album.title)
                .lineLimit(1)
        } icon: {
            AlbumCover(
                uid: album.coverPhotoUID, fallbackSystemImage: "rectangle.stack", tint: .secondary, cornerRadius: 4,
                feed: thumbnailFeed.feedCore, revision: sourceAnalysisRevision
            )
            .frame(width: 20, height: 20)
        }
    }
}

private struct SharedAlbumSidebarRow: View {
    let album: SharedAlbumSummary
    let presentation: SharedAlbumPresentation
    let thumbnailFeed: ThumbnailFeed
    let sourceAnalysisRevision: UInt64

    /// The row stays compact; the read-only reason lives in the tooltip and accessibility hint.
    private var helpText: String {
        [presentation.detailLine, presentation.invitationDetail, presentation.writeRestrictionReason]
            .compactMap { $0 }
            .joined(separator: "\n")
    }

    var body: some View {
        HStack(spacing: 8) {
            AlbumCover(
                uid: album.coverPhotoUID, fallbackSystemImage: "person.2.crop.square.stack", tint: .secondary,
                cornerRadius: 6,
                feed: thumbnailFeed.feedCore, revision: sourceAnalysisRevision
            )
            .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(album.title)
                    .lineLimit(1)
                Text(presentation.detailLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let invitation = presentation.invitationDetail {
                    Text(invitation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .help(helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityHint(presentation.accessibilityHint ?? "")
    }
}

/// Accepts photos dragged from the grid. Only the app's own photo references count; files from other apps are
/// refused, so a drop never uploads anything.
private struct AlbumPhotoDropTarget: ViewModifier {
    let isEnabled: Bool
    let onDrop: ([PhotoUID]) -> Void
    @State private var isTargeted = false

    private static let referenceType = UTType(exportedAs: PhotoDragReference.typeIdentifier)

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(isTargeted ? 0.3 : 0))
            )
            .onDrop(of: isEnabled ? [Self.referenceType] : [], isTargeted: $isTargeted) { _ in
                // The item providers of this drop carry no types, so read the references from the drag itself.
                let references = PhotoDragPasteboard.references(on: NSPasteboard(name: .drag))
                // Refusing a drop without photos lets the system return the drag instead of showing it as taken.
                guard !references.uids.isEmpty else { return false }
                // This drag delivers no files to other apps, so the grid stops preparing them.
                PhotoDragReference.postInternalDrop(sessions: references.sessions)
                onDrop(references.uids)
                return true
            }
    }
}
