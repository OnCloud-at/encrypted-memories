import AlbumCore
import AlbumsFeature
import DesignSystemCore
import GridCore
import MLSearchFeature
import MediaCacheUIKitAdapter
import PhotoViewerCore
import PhotosCore
import SwiftUI
import TimelineCore
import UploadCore

/// Renders the shared `CollectionsCatalog`. Each row opens its `PhotoFilter` route.
///
/// Album actions route through the shared AlbumCore facade; this screen owns only native navigation and chrome.
struct MobileCollectionsScreen: View {
    /// `@Environment` over the `@Observable` model: Collections reads only `backend`/`thumbnailFeed`, so a
    /// timeline snapshot change no longer re-renders this list.
    @Environment(MobileLibraryModel.self) private var model
    @Environment(MobileSceneContext.self) private var sceneContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The pushed routes; a link or Shortcuts action can set it.
    @Binding var path: [PhotoFilter]
    @State private var albumGrid = AlbumCoverGrid(width: 0)
    @State private var showCreateAlbum = false
    @State private var pendingSharedAlbumLeave: SharedAlbumSummary?

    private struct AlbumsReloadKey: Equatable {
        var backendReady: Bool
        var revision: Int
    }

    private var catalog: CollectionsCatalog {
        CollectionsCatalog(
            showsAlbums: model.albumActions?.showsAlbumsSection == true,
            showsSharedAlbums: model.albumActions?.showsSharedAlbumsSection == true,
            smartCollections: model.smartSearch?.snapshot.smartCollections ?? [],
            offersSmartSearch: model.smartSearch?.snapshot.canBeTurnedOn == true,
            duplicateCount: model.duplicates.map { $0.knownDuplicateCount ?? 0 })
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(catalog.sections, id: \.self) { section in
                    Section {
                        switch section {
                        case .albums: albumsSection
                        case .sharedWithMe: sharedAlbumsSection
                        case .top, .smartCollections, .mediaTypes, .utilities:
                            if section == .smartCollections, catalog.offersSmartSearch { smartSearchRow }
                            ForEach(catalog.routes(in: section), id: \.self, content: routeRow)
                        }
                    } header: {
                        if let title = section.title { header(title, of: section) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .measuresAlbumCovers($albumGrid)
            .navigationDestination(for: PhotoFilter.self, destination: destination)
            .mobileNavigationTitle(String(localized: "tab.collections"))
            .toolbar {
                if model.albumActions?.canCreate == true {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                showCreateAlbum = true
                            } label: {
                                Label(L10n.string("albums.create_title"), systemImage: "rectangle.stack.badge.plus")
                            }
                        } label: {
                            Label(L10n.string("albums.create_title"), systemImage: "plus")
                        }
                        .accessibilityLabel(L10n.string("albums.create_title"))
                    }
                    .mobileVisibilityPriority(.high)
                }
            }
            .task(id: AlbumsReloadKey(backendReady: model.backend != nil, revision: model.albumCatalogRevision)) {
                await loadAlbums()
            }
            .refreshable { await loadAlbums() }
            // Without an album, this list offers what is left to do; the page with all albums has nothing.
            .onChange(of: model.albumActions?.albums.isEmpty == true) { _, isEmpty in
                if isEmpty { path.removeAll { $0 == .albums } }
            }
            .onChange(of: model.smartSearch?.snapshot.isOff == true) { _, isOff in
                if isOff { path.removeAll { $0.smartCollection != nil } }
            }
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
                    Task {
                        _ = await model.albumActions?.leaveSharedAlbum(album)
                        pendingSharedAlbumLeave = nil
                    }
                }
                Button(L10n.string("action.cancel"), role: .cancel) {
                    pendingSharedAlbumLeave = nil
                }
            } message: {
                Text(L10n.string("albums.leave_shared_message"))
            }
            .alert(
                model.albumActions?.actionFailure?.title ?? "",
                isPresented: Binding(
                    get: { model.albumActions?.actionFailure != nil },
                    set: { if !$0 { model.albumActions?.clearActionFailure() } }
                )
            ) {
                Button(L10n.string("action.ok"), role: .cancel) {
                    model.albumActions?.clearActionFailure()
                }
            } message: {
                Text(model.albumActions?.actionFailure?.message ?? "")
            }
            .sheet(isPresented: $showCreateAlbum) {
                if let coordinator = model.albumActions {
                    AlbumCreationSheet(
                        coordinator: coordinator,
                        regularPresentation: AlbumPresentationTraits.usesRegularSizing(
                            horizontal: horizontalSizeClass, vertical: verticalSizeClass),
                        onAlbumsChanged: { model.noteAlbumsChanged() },
                        onCompleted: { _ in showCreateAlbum = false }
                    )
                }
            }
        }
    }

    private var smartSearchRow: some View {
        Button {
            sceneContext.settingsPath = [.smartSearch]
            sceneContext.settingsPresented = true
        } label: {
            MobileCollectionRow(
                systemImage: "sparkle.magnifyingglass", title: L10n.string("smartcollections.smart_search_off"),
                titleColor: ProtonColor.primary)
        }
        .accessibilityIdentifier("smartcollections.turnOn")
    }

    private func routeRow(_ route: PhotoFilter) -> some View {
        NavigationLink(value: route) {
            MobileCollectionRow(systemImage: route.systemImage, title: route.title)
        }
        .badge(route == .duplicates ? model.duplicates?.knownDuplicateCount ?? 0 : 0)
        .accessibilityIdentifier(route.entryIdentifier)
    }

    @ViewBuilder private func destination(_ route: PhotoFilter) -> some View {
        switch route {
        case .albums:
            MobileAlbumOverviewScreen { path.append($0) }
        case .duplicates:
            if let duplicates = model.duplicates {
                MobileDuplicatesScreen(model: duplicates, feed: model.thumbnailFeed)
            }
        default:
            MobileFilterGridScreen(filter: route)
        }
    }

    /// The Albums header leads to every album when the section does not show all of them.
    private func header(_ title: String, of section: CollectionsSection) -> some View {
        // Large text needs the whole width for each of the two.
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            Text(title)
            if section == .albums, let albums = model.albumActions?.albums,
                albums.count > albumGrid.coversInCollections
            {
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                Button(L10n.string("collections.see_all_albums")) { path.append(.albums) }
                    .font(.subheadline)
                    // A full touch target without a taller header.
                    .padding(.vertical, 12).contentShape(.rect).padding(.vertical, -12)
                    .accessibilityLabel("\(L10n.string("collections.see_all_albums")), \(title)")
                    .accessibilityIdentifier("collections.seeAllAlbums")
            }
        }
    }

    @ViewBuilder private var albumsSection: some View {
        if let coordinator = model.albumActions {
            if coordinator.showsAlbumLoadingPlaceholder {
                // The covers replace these shapes in place, so the sections below do not move.
                MobileAlbumCovers(
                    albums: (0..<albumGrid.coversInCollections).map {
                        AlbumSummary(id: "loading-\($0)", title: "Album", photoCount: 0, coverPhotoID: nil)
                    }, columns: albumGrid.columns
                ) { _ in }
                .redacted(reason: .placeholder)
                .disabled(true)
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L10n.string("albums.loading"))
            } else if let message = coordinator.loadErrorMessage, coordinator.albums.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(message).foregroundStyle(ProtonColor.textNorm)
                    if coordinator.loadFailure?.canRetry == true {
                        RetryButton(.compact) { Task { await loadAlbums() } }
                    }
                }
            } else if coordinator.albums.isEmpty {
                Button {
                    showCreateAlbum = true
                } label: {
                    MobileCollectionRow(
                        systemImage: "plus", title: L10n.string("albums.create_title"), titleColor: ProtonColor.primary)
                }
            } else {
                MobileAlbumCovers(
                    albums: Array(coordinator.albums.prefix(albumGrid.coversInCollections)), columns: albumGrid.columns
                ) {
                    path.append($0)
                }
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder private var sharedAlbumsSection: some View {
        if let coordinator = model.albumActions {
            if coordinator.showsSharedAlbumLoadingPlaceholder {
                HStack {
                    ProgressSpinner()
                    Text(L10n.string("collections.loading_shared_albums"))
                        .foregroundStyle(ProtonColor.textWeak)
                }
            } else if let message = coordinator.sharedLoadErrorMessage, coordinator.sharedAlbums.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(message).foregroundStyle(ProtonColor.textNorm)
                    if coordinator.sharedLoadFailure?.canRetry == true {
                        RetryButton(.compact) { Task { await coordinator.refreshSharedAlbums() } }
                    }
                }
            } else {
                ForEach(coordinator.sharedAlbums) { album in
                    NavigationLink(
                        value: PhotoFilter.sharedAlbum(
                            volumeID: album.node.volumeID, nodeID: album.node.nodeID, title: album.title)
                    ) {
                        MobileSharedAlbumRow(album: album, presentation: coordinator.presentation(for: album))
                    }
                    .swipeActions {
                        if coordinator.canLeaveSharedAlbum {
                            Button(role: .destructive) {
                                pendingSharedAlbumLeave = album
                            } label: {
                                Label(
                                    L10n.string("albums.leave_shared_action"),
                                    systemImage: "rectangle.portrait.and.arrow.right"
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private func loadAlbums() async {
        guard let coordinator = model.albumActions else { return }
        async let owned: Void = coordinator.refresh()
        async let shared: Void = coordinator.refreshSharedAlbums()
        _ = await (owned, shared)
    }
}

private struct MobileSharedAlbumRow: View {
    @Environment(MobileLibraryModel.self) private var model
    let album: SharedAlbumSummary
    let presentation: SharedAlbumPresentation

    var body: some View {
        HStack(spacing: 12) {
            AlbumCover(
                uid: album.coverPhotoUID, fallbackSystemImage: "person.2.crop.square.stack.fill",
                tint: ProtonColor.primary, cornerRadius: 10, feed: model.thumbnailFeed?.feedCore,
                revision: model.sourceAnalysisRevision
            )
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(ProtonColor.textNorm)
                Text(presentation.detailLine)
                    .font(.caption)
                    .foregroundStyle(ProtonColor.textWeak)
                    .lineLimit(1)
                if let invitation = presentation.invitationDetail {
                    Text(invitation)
                        .font(.caption)
                        .foregroundStyle(ProtonColor.textWeak)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityHint(presentation.accessibilityHint ?? "")
    }
}

private struct MobileCollectionRow: View {
    let systemImage: String
    let title: String
    var titleColor = ProtonColor.textNorm

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                // The symbol stays inside its tile; the text beside it grows on.
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .foregroundStyle(ProtonColor.primary)
                .frame(width: 44, height: 44)
                .background(ProtonColor.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(titleColor)
        }
        .padding(.vertical, 4)
    }
}
