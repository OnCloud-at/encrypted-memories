import AlbumCore
import AlbumsFeature
import DesignSystemCore
import GridCore
import MediaCacheUIKitAdapter
import PhotoViewerCore
import PhotosCore
import SwiftUI
import TimelineCore
import UIKit
import UploadCore

/// Hosts smart filters, albums, and Trash through the shared `PhotoFilter` routes. Each route opens the
/// shared timeline grid; a new smart filter adds a row instead of another screen.
///
/// Album actions route through the shared AlbumCore facade; this screen owns only native navigation and chrome.
struct MobileCollectionsScreen: View {
    /// `@Environment` over the `@Observable` model: Collections reads only `backend`/`thumbnailFeed`, so a
    /// timeline snapshot change no longer re-renders this list.
    @Environment(MobileLibraryModel.self) private var model
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// The pushed smart collections; a link or Shortcuts action can set it.
    @Binding var path: [PhotoTag]
    @State private var showCreateAlbum = false
    @State private var pendingSharedAlbumLeave: SharedAlbumSummary?
    @State private var featureRestriction: AppFeatureRestriction?

    private struct AlbumsReloadKey: Equatable {
        var backendReady: Bool
        var revision: Int
    }

    /// Server-backed smart filters in the same set and order as the Mac sidebar. Titles and icons come from the
    /// localized `PhotoTag` values.
    static let smartCategories: [PhotoTag] = PhotoTag.allCases
    private var smartCategories: [PhotoTag] { Self.smartCategories }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section(String(localized: "collections.section_library")) {
                    ForEach(smartCategories, id: \.rawValue) { tag in
                        NavigationLink(value: tag) {
                            MobileCollectionRow(systemImage: tag.systemImage, title: tag.title)
                        }
                    }
                    NavigationLink {
                        MobileFilterGridScreen(title: String(localized: "collections.trash"), filter: .trash)
                    } label: {
                        MobileCollectionRow(systemImage: "trash", title: String(localized: "collections.trash"))
                    }
                }

                if let duplicates = model.duplicates {
                    Section(String(localized: "collections.section_utilities")) {
                        NavigationLink {
                            MobileDuplicatesScreen(model: duplicates, feed: model.thumbnailFeed)
                        } label: {
                            MobileCollectionRow(systemImage: "square.on.square", title: L10n.string("duplicates.title"))
                        }
                        .badge(duplicates.knownDuplicateCount ?? 0)
                        .accessibilityIdentifier("duplicates.entry")
                    }
                }

                Section(String(localized: "collections.section_albums")) {
                    albumsSection
                }
                if model.albumActions?.canListSharedWithMe == true {
                    Section(L10n.string("collections.section_shared_with_me")) {
                        sharedAlbumsSection
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationDestination(for: PhotoTag.self) { tag in
                MobileFilterGridScreen(title: tag.title, filter: .tag(tag))
            }
            .mobileNavigationTitle(String(localized: "tab.collections"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showCreateAlbum = true
                        } label: {
                            Label(L10n.string("albums.create_title"), systemImage: "rectangle.stack.badge.plus")
                        }
                        .disabled(model.albumActions?.canCreate != true)
                    } label: {
                        Label(L10n.string("albums.create_title"), systemImage: "plus")
                    }
                    .accessibilityLabel(L10n.string("albums.create_title"))
                }
                .mobileVisibilityPriority(.high)
            }
            .task(id: AlbumsReloadKey(backendReady: model.backend != nil, revision: model.albumCatalogRevision)) {
                await loadAlbums()
            }
            .refreshable { await loadAlbums() }
            .featureRestrictionAlert($featureRestriction)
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

    @ViewBuilder private var albumsSection: some View {
        if let coordinator = model.albumActions {
            if coordinator.showsAlbumLoadingPlaceholder {
                HStack {
                    ProgressSpinner()
                    Text("collections.loading_albums").foregroundStyle(ProtonColor.textWeak)
                }
            } else if let message = coordinator.loadErrorMessage, coordinator.albums.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(message).foregroundStyle(ProtonColor.textNorm)
                    if coordinator.loadFailure?.canRetry == true {
                        RetryButton(.compact) { Task { await loadAlbums() } }
                    }
                }
            } else if coordinator.albums.isEmpty {
                Text("collections.empty_albums").foregroundStyle(ProtonColor.textWeak)
            } else {
                ForEach(coordinator.albums) { album in
                    NavigationLink {
                        MobileFilterGridScreen(title: album.title, filter: .album(id: album.id, title: album.title))
                    } label: {
                        MobileAlbumRow(album: album)
                    }
                }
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
            } else if coordinator.sharedAlbums.isEmpty {
                Text(L10n.string("collections.empty_shared_albums"))
                    .foregroundStyle(ProtonColor.textWeak)
            } else {
                ForEach(coordinator.sharedAlbums) { album in
                    NavigationLink {
                        MobileFilterGridScreen(
                            title: album.title,
                            filter: .sharedAlbum(
                                volumeID: album.node.volumeID, nodeID: album.node.nodeID, title: album.title))
                    } label: {
                        MobileSharedAlbumRow(album: album, presentation: coordinator.presentation(for: album))
                    }
                    .swipeActions {
                        if coordinator.canLeaveSharedAlbum {
                            Button(role: .destructive) {
                                pendingSharedAlbumLeave = $featureRestriction.admits(.albumRemoval) ? album : nil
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

/// Row cover shared by owned and shared album rows and the Duplicates screen. Shows a symbol until the
/// thumbnail feed has the cover in memory or on disk.
struct MobileAlbumCover: View {
    @Environment(MobileLibraryModel.self) private var model
    let coverUID: PhotoUID?
    let fallbackSystemImage: String
    var size: CGFloat = 44
    @State private var coverImage: UIImage?
    @State private var loadedCoverUID: PhotoUID?

    private struct CoverLoadKey: Equatable {
        let uid: PhotoUID?
        let analysisRevision: UInt64
    }

    var body: some View {
        ZStack {
            ProtonColor.primary.opacity(0.12)
            if let coverImage {
                Image(uiImage: coverImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: fallbackSystemImage)
                    .font(.title3)
                    .foregroundStyle(ProtonColor.primary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: CoverLoadKey(uid: coverUID, analysisRevision: model.sourceAnalysisRevision)) {
            if loadedCoverUID != coverUID {
                coverImage = nil
                loadedCoverUID = coverUID
            }
            guard coverImage == nil else { return }
            guard let coverUID, let feed = model.thumbnailFeed else { return }
            coverImage = feed.memoryImage(for: coverUID)
            if coverImage == nil {
                let analysed = await feed.analysisImage(for: coverUID)
                // A cancelled read answers nil; it must not blank a cover that the task of the new key set.
                guard !Task.isCancelled else { return }
                coverImage = analysed
            }
        }
    }
}

private struct MobileSharedAlbumRow: View {
    let album: SharedAlbumSummary
    let presentation: SharedAlbumPresentation

    var body: some View {
        HStack(spacing: 12) {
            MobileAlbumCover(coverUID: album.coverPhotoUID, fallbackSystemImage: "person.2.crop.square.stack.fill")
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

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(ProtonColor.primary)
                .frame(width: 44, height: 44)
                .background(ProtonColor.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(ProtonColor.textNorm)
        }
        .padding(.vertical, 4)
    }
}

private struct MobileAlbumRow: View {
    let album: AlbumSummary

    var body: some View {
        HStack(spacing: 12) {
            MobileAlbumCover(coverUID: album.coverPhotoUID, fallbackSystemImage: "rectangle.stack.fill")
            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(ProtonColor.textNorm)
                Text(L10n.string("albums.photo_count \(album.photoCount)"))
                    .font(.caption)
                    .foregroundStyle(ProtonColor.textWeak)
            }
        }
        .padding(.vertical, 4)
    }
}
