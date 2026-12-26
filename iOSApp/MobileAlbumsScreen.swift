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

/// Renders the shared `CollectionsCatalog`. Each button opens its `PhotoFilter` route.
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
    @State private var people = PeopleModel()

    private var portrait: PeopleThumbnail {
        { await model.thumbnailFeed?.feedCore.cachedDecoded(for: $0)?.image }
    }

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
            duplicateCount: model.duplicates?.collectionBadge,
            showsPeople: model.smartSearch?.snapshot.isEnabled == true)
    }

    var body: some View {
        let catalog = catalog
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(catalog.sections, id: \.self) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            if let title = section.title { header(title, of: section) }
                            switch section {
                            case .albums: albumsSection
                            case .sharedWithMe: sharedAlbumsSection
                            case .top, .smartCollections, .mediaTypes, .utilities:
                                if section == .smartCollections, catalog.offersSmartSearch {
                                    smartSearchButton
                                } else {
                                    routeButtons(in: section, of: catalog)
                                }
                            }
                        }
                    }
                }
                .scenePadding(.horizontal)
                .padding(.vertical)
            }
            .background(ProtonColor.groupedBackground)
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
            // Without an album, this screen offers what is left to do; the page with all albums has nothing.
            .onChange(of: model.albumActions?.albums.isEmpty == true) { _, isEmpty in
                if isEmpty { path.removeAll { $0 == .albums } }
            }
            .onChange(of: model.albumActions?.sharedAlbums.isEmpty == true) { _, isEmpty in
                if isEmpty { path.removeAll { $0 == .sharedAlbums } }
            }
            .onChange(of: model.smartSearch?.snapshot.smartCollections ?? []) { _, available in
                path.removeAll { route in route.smartCollection.map { !available.contains($0) } ?? false }
            }
            .onChange(of: model.smartSearch?.snapshot.isEnabled) { _, enabled in
                if enabled != true { path.removeAll { $0.needsSmartSearch } }
            }
            // A page with all albums shows the failures itself.
            .albumActionFailureAlert(
                path.contains(.albums) || path.contains(.sharedAlbums) ? nil : model.albumActions
            )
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
        .followPeople(people, route: path.last, search: model.smartSearch) {
            if path.last?.personID != nil { path.removeLast() }
        }
    }

    private var smartSearchButton: some View {
        MobileCollectionsGrid(grid: albumGrid, columns: 1) {
            MobileCollectionButton(
                title: L10n.string("smartcollections.smart_search_off"), systemImage: "sparkle.magnifyingglass",
                isAction: true
            ) {
                sceneContext.settingsPath = [.smartSearch]
                sceneContext.settingsPresented = true
            }
            .accessibilityIdentifier("smartcollections.turnOn")
        }
    }

    private func routeButtons(in section: CollectionsSection, of catalog: CollectionsCatalog) -> some View {
        MobileCollectionsGrid(grid: albumGrid, columns: albumGrid.buttonColumns(at: dynamicTypeSize)) {
            ForEach(catalog.routes(in: section), id: \.self) { route in
                MobileCollectionButton(
                    title: route.title, systemImage: route.systemImage, count: catalog.badge(for: route)
                ) { open(route) }
                .accessibilityIdentifier(route.entryIdentifier)
            }
        }
    }

    /// One tap opens one screen, also when a second tap arrives before it covers the button.
    private func open(_ route: PhotoFilter) {
        if path.last != route { path.append(route) }
    }

    @ViewBuilder private func destination(_ route: PhotoFilter) -> some View {
        switch route {
        case .albums, .sharedAlbums:
            MobileAlbumOverviewScreen(route: route, open: open)
        case .people:
            PeopleScreen(
                model: people, thumbnail: portrait,
                openSettings: {
                    sceneContext.settingsPath = [.smartSearch]
                    sceneContext.settingsPresented = true
                }
            ) { open(.person($0.id.rawValue)) }
            .personSheets(people, thumbnail: portrait) { AnyView(PersonContactPicker(select: $0)) }
        case .person:
            MobileFilterGridScreen(filter: route, people: people)
                .personSheets(people, thumbnail: portrait) { AnyView(PersonContactPicker(select: $0)) }
        case .duplicates:
            if let duplicates = model.duplicates {
                MobileDuplicatesScreen(model: duplicates, feed: model.thumbnailFeed)
            }
        default:
            MobileFilterGridScreen(filter: route)
        }
    }

    /// The page with every album, while the section does not show all of them.
    private func page(behind section: CollectionsSection) -> PhotoFilter? {
        guard let coordinator = model.albumActions else { return nil }
        return switch section {
        case .albums where coordinator.albums.count > albumGrid.coversInCollections: .albums
        case .sharedWithMe where coordinator.sharedAlbums.count > albumGrid.buttonsInCollections(at: dynamicTypeSize):
            .sharedAlbums
        default: nil
        }
    }

    private func header(_ title: String, of section: CollectionsSection) -> some View {
        // Large text needs the whole width for each of the two.
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            Text(title)
                .font(.headline)
                .foregroundStyle(ProtonColor.textWeak)
                .accessibilityAddTraits(.isHeader)
            if let page = page(behind: section) {
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                Button(L10n.string("collections.see_all_albums")) { open(page) }
                    .font(.subheadline)
                    // A full touch target without a taller header.
                    .padding(.vertical, 12).contentShape(.rect).padding(.vertical, -12)
                    .accessibilityLabel("\(L10n.string("collections.see_all_albums")), \(title)")
                    .accessibilityIdentifier(page.entryIdentifier)
            }
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder private var albumsSection: some View {
        if let coordinator = model.albumActions {
            if coordinator.showsAlbumLoadingPlaceholder {
                // The covers replace these shapes in place, so the sections below do not move.
                MobileAlbumCovers(
                    albums: (0..<albumGrid.coversInCollections).map {
                        AlbumSummary(id: "loading-\($0)", title: "Album", photoCount: 0, coverPhotoID: nil)
                    }, grid: albumGrid
                ) { _ in }
                .redacted(reason: .placeholder)
                .disabled(true)
                .collectionsCard()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L10n.string("albums.loading"))
            } else if let message = coordinator.loadErrorMessage, coordinator.albums.isEmpty {
                loadFailure(message, canRetry: coordinator.loadFailure?.canRetry == true, retry: loadAlbums)
            } else if coordinator.albums.isEmpty {
                MobileCollectionsGrid(grid: albumGrid, columns: 1) {
                    MobileCollectionButton(
                        title: L10n.string("albums.create_title"), systemImage: "plus", isAction: true
                    ) { showCreateAlbum = true }
                }
            } else {
                MobileAlbumCovers(
                    albums: Array(coordinator.albums.prefix(albumGrid.coversInCollections)), grid: albumGrid, open: open
                )
                .collectionsCard()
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
                .collectionsCard()
            } else if let message = coordinator.sharedLoadErrorMessage, coordinator.sharedAlbums.isEmpty {
                loadFailure(
                    message, canRetry: coordinator.sharedLoadFailure?.canRetry == true,
                    retry: coordinator.refreshSharedAlbums)
            } else {
                MobileSharedAlbumButtons(
                    coordinator: coordinator,
                    albums: Array(
                        coordinator.sharedAlbums.prefix(albumGrid.buttonsInCollections(at: dynamicTypeSize))),
                    grid: albumGrid, open: open
                )
            }
        }
    }

    private func loadFailure(
        _ message: String, canRetry: Bool, retry: @escaping () async -> Void
    ) -> some View {
        MobileCollectionsGrid(grid: albumGrid, columns: 1) {
            VStack(alignment: .leading, spacing: 6) {
                Text(message).foregroundStyle(ProtonColor.textNorm)
                if canRetry { RetryButton(.compact) { Task { await retry() } } }
            }
            .collectionsCard()
        }
    }

    private func loadAlbums() async {
        guard let coordinator = model.albumActions else { return }
        async let owned: Void = coordinator.refresh()
        async let shared: Void = coordinator.refreshSharedAlbums()
        _ = await (owned, shared)
    }
}

/// One button for each album that others share with the account. A long press tells who shares it and offers to leave it.
struct MobileSharedAlbumButtons: View {
    @Environment(MobileLibraryModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let coordinator: AlbumActionCoordinator
    let albums: [SharedAlbumSummary]
    let grid: AlbumCoverGrid
    let open: (PhotoFilter) -> Void
    @State private var pendingLeave: SharedAlbumSummary?

    var body: some View {
        MobileCollectionsGrid(grid: grid, columns: grid.buttonColumns(at: dynamicTypeSize)) {
            ForEach(albums) { album in
                let presentation = coordinator.presentation(for: album)
                Button {
                    open(.sharedAlbum(volumeID: album.node.volumeID, nodeID: album.node.nodeID, title: album.title))
                } label: {
                    MobileCollectionButtonLabel(
                        title: album.title, subtitle: album.owner?.isEmpty == false ? album.owner : nil
                    ) {
                        AlbumCover(
                            uid: album.coverPhotoUID, fallbackSystemImage: "person.2.crop.square.stack.fill",
                            tint: ProtonColor.primary, cornerRadius: 7, feed: model.thumbnailFeed?.feedCore,
                            revision: model.sourceAnalysisRevision
                        )
                        .frame(width: 30, height: 30)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    // The button cuts a long title.
                    Section(album.title) {
                        Text(presentation.detailLine)
                        if let invitation = presentation.invitationDetail { Text(invitation) }
                    }
                    if coordinator.canLeaveSharedAlbum {
                        Button(role: .destructive) {
                            pendingLeave = album
                        } label: {
                            Label(
                                L10n.string("albums.leave_shared_action"),
                                systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }
                .accessibilityLabel(presentation.accessibilityLabel)
                .accessibilityHint(presentation.accessibilityHint ?? "")
                .accessibilityActions {
                    if coordinator.canLeaveSharedAlbum {
                        Button(L10n.string("albums.leave_shared_action")) { pendingLeave = album }
                    }
                }
                .accessibilityIdentifier("collections.sharedAlbum.\(album.node.nodeID)")
            }
        }
        .confirmationDialog(
            L10n.string("albums.leave_shared_title"),
            isPresented: Binding(get: { pendingLeave != nil }, set: { if !$0 { pendingLeave = nil } }),
            titleVisibility: .visible, presenting: pendingLeave
        ) { album in
            Button(L10n.string("albums.leave_shared_action"), role: .destructive) {
                Task { _ = await coordinator.leaveSharedAlbum(album) }
            }
            Button(L10n.string("action.cancel"), role: .cancel) {}
        } message: { _ in
            Text(L10n.string("albums.leave_shared_message"))
        }
    }
}

/// A place to open in Collections, or with `isAction` something to do there.
private struct MobileCollectionButton: View {
    let title: String
    let systemImage: String
    var count = 0
    var isAction = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            MobileCollectionButtonLabel(title: title, count: count, titleColor: isAction ? ProtonColor.primary : nil) {
                Image(systemName: systemImage)
                    .font(.body)
                    // The symbol keeps its place; the text beside it grows on.
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .foregroundStyle(ProtonColor.primary)
                    .frame(width: 24)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct MobileCollectionButtonLabel<Icon: View>: View {
    let title: String
    var subtitle: String?
    var count = 0
    var titleColor: Color?
    @ViewBuilder let icon: Icon
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 8) {
            icon
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(titleColor ?? ProtonColor.textNorm)
                    // One long word gets smaller before it breaks; several words use more lines. With a second line
                    // of text, only the largest sizes do.
                    .lineLimit((subtitle == nil ? title.contains(" ") : dynamicTypeSize.isAccessibilitySize) ? nil : 1)
                    .minimumScaleFactor(subtitle == nil ? 0.7 : 1)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(ProtonColor.textWeak)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if count > 0 {
                Text(count, format: .number).font(.callout).monospacedDigit().foregroundStyle(ProtonColor.textWeak)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 8))
        .frame(minHeight: 50)
        .background(ProtonColor.groupedCard, in: .rect(cornerRadius: 16))
        .contentShape(.rect(cornerRadius: 16))
    }
}

private extension View {
    /// The card of a section whose content brings none.
    func collectionsCard() -> some View {
        padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ProtonColor.groupedCard, in: .rect(cornerRadius: 26))
    }
}
