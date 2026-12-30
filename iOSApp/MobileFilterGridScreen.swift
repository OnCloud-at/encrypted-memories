import AlbumCore
import AlbumsFeature
import DesignSystemCore
import GridCore
import MLSearchFeature
import PhotoViewerCore
import PhotosCore
import SwiftUI
import TimelineCore
import TimelineUIKitFeature
import UIKit
import UploadCore
import UploadFeature

/// Presents the shared timeline grid for a `PhotoFilter` route. The route supplies the title and data source.
struct MobileFilterGridScreen: View {
    @Environment(MobileLibraryModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let filter: PhotoFilter
    var people: PeopleModel? = nil

    @Environment(MobileViewerRouter.self) private var viewerRouter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var snapshotReconciler = TimelineSnapshotReconciler()
    private var snapshot: TimelineSnapshot { snapshotReconciler.snapshot }
    /// Photos deleted before upload join "Zuletzt gelöscht" with a "Nicht gesichert" badge.
    private var pendingTrash: PendingTrashPresentation { filter == .trash ? model.pendingTrash : .empty }
    private var displayedItems: [PhotoItem] {
        pendingTrash.merged(intoNewestFirst: snapshotReconciler.presentationItems)
    }
    private var isRouteEmpty: Bool { snapshot.isEmpty && pendingTrash.isEmpty }
    @State private var phase: Phase = .loading
    private var personGridIsCurrent: Bool {
        filter.personID == nil || people?.shouldCloseDetail == false
    }
    @State private var smartCollections = SmartCollectionModel()
    @State private var selection = MobileGridSelectionController()
    @State private var contextMenu = MobileGridContextMenuController()
    @State private var emptyPrompt: RecentlyDeletedEmptying.Prompt?
    @State private var confirmDeleteAlbum = false
    @State private var isDeletingAlbum = false
    @State private var isRestoring = false
    @State private var isEmptyingTrash = false
    @State private var actionError: String?
    @State private var actionErrorTitle = ""
    @State private var showAlbumPicker = false
    @State private var showAlbumPhotoActions = false
    @State private var isRemovingFromAlbum = false
    /// The Add Photos picker of this album while it is open.
    @State private var addPhotosPicker: AlbumPhotoPickerModel?
    @State private var networkMonitor = NetworkMonitor.shared

    private enum Phase: Equatable {
        case loading, loaded
        case collectionFailed
        case failed(message: String, retryable: Bool)
    }

    /// The open smart collection; nil on every other route.
    private var collection: ShownSmartCollection? {
        if let id = filter.personID { return people?.collection(for: id) ?? .init(route: filter, content: .loading) }
        return filter.smartCollection.map(smartCollections.collection)
    }

    /// What the grid needs to rebuild. Analysis hints update independently in the navigation chrome and empty copy.
    private struct CollectionSource: Equatable {
        let route: PhotoFilter
        let photos: Set<PhotoUID>?
        let failed: Bool
        let libraryRevision: UInt64
        let isLibraryLoading: Bool
    }

    private var collectionSource: CollectionSource? {
        collection.map {
            CollectionSource(
                route: $0.route,
                photos: $0.photos,
                failed: $0.content == .failed,
                libraryRevision: model.timelineRevision,
                isLibraryLoading: model.loadState.isLoading)
        }
    }

    var body: some View {
        alertContent
            .mobileGridContextMenu(
                contextMenu, model: model, shown: { isShownForDeletion }, onRemoved: removeContextItems
            )
            .task(id: filter) {
                if filter.personID != nil { return await load() }
                guard let id = filter.smartCollection else {
                    snapshotReconciler.reset()
                    return await load()
                }
                await smartCollections.follow(id, in: model.smartSearch)
            }
            .task(id: collectionSource) {
                if collectionSource != nil { await load() }
            }
            .onChange(of: viewerRouter.completedMutation) { _, mutation in
                guard let mutation, snapshot.index(of: mutation.uid) != nil else { return }
                reconcileCompletedViewerMutation(mutation)
            }
            .onChange(of: networkMonitor.didRecentlyRestoreConnection) { _, restored in
                guard restored, case .failed(_, true) = phase else { return }
                Task { await load() }
            }
            .onDisappear {
                emptyPrompt = nil
                snapshotReconciler.invalidatePendingWork()
                showAlbumPicker = false
                showAlbumPhotoActions = false
                selection.finish()
            }
    }

    private var navigationContent: some View {
        ZStack {
            ProtonColor.backgroundNorm.ignoresSafeArea()
            gridContent
        }
        .mobileNavigationTitle(
            selection.barTitle(default: filter.title), isVisible: people == nil || selection.isSelecting
        )
        .navigationSubtitle(selection.isSelecting ? "" : collection?.hint ?? "")
        .mobileSelectionBars(isSelecting: selection.isSelecting)
        .toolbar(content: routeToolbarContent)
        .mobileAlbumPicker(isPresented: $showAlbumPicker, picker: albumPicker)
    }

    private var libraryLoadFailure: (message: String, retryable: Bool)? {
        collection != nil && model.snapshot.isEmpty ? model.loadState.failure : nil
    }

    @ViewBuilder private var gridContent: some View {
        if let failure = libraryLoadFailure {
            // Without the library, nobody knows which photos the collection holds.
            LibraryLoadErrorView(message: failure.message, retryable: failure.retryable) {
                Task { await model.retry() }
            }
            .remoteFailure(.prominent, retryable: failure.retryable)
        } else {
            routeContent
        }
    }

    private var emptyCopy: PhotoFilterEmptyStateCopy {
        guard let collection else { return filter.emptyStateCopy }
        return model.isCompletelyEmpty ? PhotoFilter.all.emptyStateCopy : collection.emptyStateCopy
    }

    @ViewBuilder private var routeContent: some View {
        switch phase {
        case .loading:
            GridLoadingMark()
        case .collectionFailed:
            if let id = filter.smartCollection {
                LibraryLoadErrorView {
                    Task { await smartCollections.refresh(id, in: model.smartSearch) }
                }
            } else {
                ContentUnavailableView {
                    Label(L10n.string("people.unavailable"), systemImage: "person.2")
                }
            }
        case .failed(let message, let retryable):
            LibraryLoadErrorView(
                title: L10n.string("error.load_photos_title"), message: message, retryable: retryable
            ) { Task { await load() } }
            .remoteFailure(.prominent, retryable: retryable)
        case .loaded:
            if !personGridIsCurrent {
                GridLoadingMark()
            } else if isRouteEmpty {
                LibraryEmptyView(copy: emptyCopy)
            } else if let feed = model.thumbnailFeed {
                UIKitTimelineGrid(
                    items: displayedItems,
                    thumbnailFeed: feed,
                    fillOrder: .topLeading,
                    selectionMode: selection.isSelecting,
                    selectedUIDs: selection.selected,
                    uploadBadges: pendingTrash.badges,
                    onOpenPhoto: open,
                    onToggleSelection: toggleSelectionHandler,
                    onSelectionChanged: filter.isReadOnly ? nil : { selection.replace(with: $0) },
                    dragOutProvider: model.backend,
                    onDragOutFailed: {
                        actionErrorTitle = L10n.string("dragout.error.title")
                        actionError = $0.localizedMessage
                    },
                    additionalActions: people == nil
                        ? nil
                        : { items in
                            guard let people else { return [] }
                            return people.actions(for: Set(items.map(\.uid)), stillShown: stillShowsPersonPhotos).map {
                                action in
                                UIAction(title: action.title, image: UIImage(systemName: action.systemImage)) { _ in
                                    Task { _ = await action.perform() }
                                }
                            }
                        },
                    // Shared albums offer only reading actions and Save to Library; the shared policy decides.
                    contextMenuActions: {
                        contextMenu.actions(
                            for: $0, model: model,
                            context: ViewerCollectionContext(filter: filter), albumID: albumID)
                    },
                    onContextMenuAction: { action, items in
                        contextMenu.perform(
                            action, items: items, model: model, router: viewerRouter,
                            context: ViewerCollectionContext(filter: filter), albumID: albumID,
                            onRemoved: removeContextItems)
                    }
                )
                .ignoresSafeArea(edges: .bottom)
            }
        }
    }

    private var toggleSelectionHandler: ((PhotoItem) -> Void)? {
        // Shared albums are read-only: no selection mode, so no trash, album or favorite actions.
        filter.isReadOnly ? nil : { selection.toggle($0) }
    }

    private var selectionDialogContent: some View {
        navigationContent
            .mobileSharePresentation(selection: selection)
            .mobileSelectionAlerts(
                selection: selection, shown: { isShownForDeletion }, onConfirmTrash: performTrash)
    }

    private var alertContent: some View {
        selectionDialogContent
            .albumPhotoPickerSheet(
                $addPhotosPicker, library: model.timeline, albumItems: phase == .loaded ? snapshot.items : nil,
                albumRevision: snapshotReconciler.snapshotRevision,
                onAlbumChanged: {
                    model.noteAlbumsChanged()
                    Task { await load(showsLoading: false) }
                },
                grid: addPhotosGrid
            )
            .emptyTrashAlert(
                $emptyPrompt, lifetime: model.duplicatesLifetime, includesProtonTrash: !snapshot.isEmpty,
                duplicates: model.duplicateFinder, directory: model.facade?.accountDataDirectory
            ) { Task { await emptyTrash() } }
            .alert(L10n.string("albums.delete_title"), isPresented: $confirmDeleteAlbum) {
                Button(L10n.string("albums.delete_action"), role: .destructive) {
                    Task { await deleteAlbum() }
                }
                Button(L10n.string("action.cancel"), role: .cancel) {}
            } message: {
                Text(L10n.string("albums.delete_message"))
            }
            .alert(
                actionErrorTitle,
                isPresented: Binding(
                    get: { actionError != nil },
                    set: { if !$0 { actionError = nil } }
                )
            ) {
                Button(L10n.string("action.ok"), role: .cancel) { actionError = nil }
            } message: {
                Text(actionError ?? "")
            }
            .confirmationDialog(
                L10n.string("albums.remove_photos_title"),
                isPresented: $showAlbumPhotoActions,
                titleVisibility: .visible
            ) {
                Button(L10n.string("albums.remove_photos_action")) {
                    removeSelectedFromAlbum()
                }
                Button(L10n.string("action.delete"), role: .destructive) {
                    requestSelectedTrash()
                }
                Button(L10n.string("action.cancel"), role: .cancel) {}
            } message: {
                Text(L10n.string("albums.remove_photos_message"))
            }
    }

    private var albumID: String? {
        guard case .album(let id, _) = filter else { return nil }
        return id
    }

    /// The library photos this album can still take, in the library's own grid with its backup badges.
    @ViewBuilder private func addPhotosGrid(_ picker: AlbumPhotoPickerModel) -> some View {
        if let feed = model.thumbnailFeed {
            UIKitTimelineGrid(
                items: picker.candidates,
                // The candidates stay fixed while the sheet shows them.
                contentRevision: 1,
                thumbnailFeed: feed,
                selectionMode: true,
                selectedUIDs: picker.selection,
                uploadBadges: model.pendingPresentation.uploadBadges,
                onOpenPhoto: { picker.toggle($0.uid) },
                onToggleSelection: { picker.toggle($0.uid) },
                onSelectionChanged: { picker.replaceSelection(with: $0) }
            )
            .ignoresSafeArea(edges: .bottom)
            .accessibilityIdentifier("albums.addPhotos.grid")
        }
    }

    @ToolbarContentBuilder private func routeToolbarContent() -> some ToolbarContent {
        if let people {
            if !selection.isSelecting {
                ToolbarItem(placement: .principal) { PersonTitle(model: people) }
            }
            ToolbarItem(placement: .bottomBar) {
                PersonPhotoActions(
                    model: people, selection: personGridIsCurrent ? selection.selected : [],
                    stillShown: stillShowsPersonPhotos
                ) {
                    selection.finish()
                }
                .mobileControlVisibility(selection.isSelecting)
            }
            .sharedBackgroundVisibility(selection.isSelecting ? .automatic : .hidden)
        }
        ProminentToolbarItem(placement: .topBarTrailing, isProminent: selection.isSelecting) {
            topTrailingToolbarAction
        }
        .mobileVisibilityPriority(.high)
        if filter == .trash {
            ToolbarItem(placement: .bottomBar) {
                Button {
                    restoreSelected()
                } label: {
                    if isRestoring {
                        ProgressSpinner()
                    } else {
                        Label(String(localized: "trash.restore_button"), systemImage: "arrow.uturn.backward")
                    }
                }
                .disabled(selection.selected.isEmpty || selection.isBusy || isRestoring)
                .accessibilityLabel(String(localized: "trash.restore_a11y"))
                .mobileControlVisibility(selection.isSelecting)
            }
            .sharedBackgroundVisibility(selection.isSelecting ? .automatic : .hidden)
            .mobileVisibilityPriority(.high)
        } else if !filter.isReadOnly {
            MobileSelectionToolbarItems(
                selection: selection,
                canAddToAlbum: model.albumActions?.canAddPhotos == true,
                isTrashBusy: isRemovingFromAlbum,
                showAlbumPicker: $showAlbumPicker,
                onShare: startShare,
                onTrash: {
                    if albumID == nil {
                        requestSelectedTrash()
                    } else {
                        showAlbumPhotoActions = true
                    }
                },
                albumPicker: albumPicker
            )
        }
    }

    @ViewBuilder private func albumPicker(regularPresentation: Bool) -> some View {
        MobileAlbumDestinationPicker(
            model: model,
            photoUIDs: snapshot.orderedUIDs(including: selection.selected),
            regularPresentation: regularPresentation,
            onCompleted: {
                showAlbumPicker = false
                selection.finish()
            }
        )
    }

    @ViewBuilder private var topTrailingToolbarAction: some View {
        if selection.isSelecting {
            Button {
                selection.finish()
            } label: {
                MobileSelectionModeLabel(isSelecting: true)
            }
        } else if filter.personID != nil {
            if personGridIsCurrent && phase == .loaded && !isRouteEmpty {
                Button {
                    selection.toggleMode()
                } label: {
                    MobileSelectionModeLabel(isSelecting: false)
                }
                .accessibilityIdentifier("people.selectPhotos")
            }
        } else if case .album = filter {
            albumActionsMenu
        } else if filter == .trash, isEmptyingTrash || emptyPrompt == .checking {
            ProgressSpinner()
        } else if filter == .trash {
            Menu {
                Button {
                    selection.toggleMode()
                } label: {
                    Label(L10n.string("action.select"), systemImage: "checkmark.circle")
                }
                .disabled(isRouteEmpty || phase != .loaded || isEmptyingTrash)

                Divider()

                Button(role: .destructive) {
                    emptyPrompt = .checking
                } label: {
                    Label(L10n.string("trash.empty_button"), systemImage: "trash.slash")
                }
                .disabled(isRouteEmpty || phase != .loaded || isEmptyingTrash)
            } label: {
                Label(L10n.string("albums.more_actions"), systemImage: "ellipsis")
            }
            .accessibilityLabel(L10n.string("albums.more_actions"))
        }
    }

    /// A native toolbar `Menu` receives the system Liquid Glass treatment and morph animation automatically.
    private var albumActionsMenu: some View {
        Menu {
            if let coordinator = model.albumActions {
                Button {
                    guard let albumID else { return }
                    addPhotosPicker = AlbumPhotoPickerModel(albumID: albumID, coordinator: coordinator)
                } label: {
                    Label(L10n.string("albums.add_photos_menu"), systemImage: "plus")
                }
                .disabled(
                    !AlbumPhotoPickerModel.isOffered(for: filter, coordinator: coordinator) || coordinator.isWorking
                        || isDeletingAlbum)
            }

            Button {
                selection.toggleMode()
            } label: {
                Label(L10n.string("action.select"), systemImage: "checkmark.circle")
            }
            .disabled(snapshot.isEmpty || phase != .loaded)

            Divider()

            Button(role: .destructive) {
                confirmDeleteAlbum = true
            } label: {
                Label(L10n.string("albums.delete_action"), systemImage: "trash")
            }
            .disabled(isDeletingAlbum || model.facade?.albums.capabilities.canDelete != true)
        } label: {
            Label(L10n.string("albums.more_actions"), systemImage: "ellipsis")
        }
        .accessibilityLabel(L10n.string("albums.more_actions"))
    }

    /// `showsLoading` false keeps the shown grid until the new content replaces it, as after adding photos.
    private func load(showsLoading: Bool = true) async {
        guard let backend = model.backend, filter.hasTimeline else { return }
        if let collection { return await show(collection) }
        let token = snapshotReconciler.beginLoad()
        if showsLoading { phase = .loading }
        do {
            let sections = try await backend.timeline(filter: filter)
            // Build the snapshot off the main actor so opening a large album does not block the transition.
            let prepared = await Task.detached(priority: .userInitiated) {
                TimelineSnapshot(sections: sections)
            }.value
            guard !Task.isCancelled, snapshotReconciler.publishLoaded(prepared, token: token) else { return }
            phase = .loaded
        } catch {
            guard !Task.isCancelled, snapshotReconciler.isCurrent(token) else { return }
            let failure = MobileLibraryModel.loadFailure(for: error)
            phase = .failed(message: failure.message, retryable: failure.retryable)
        }
    }

    /// Shows the photos of the collection that the library holds. Without the library nothing is known yet.
    private func show(_ collection: ShownSmartCollection) async {
        guard !Task.isCancelled else { return }
        if filter.personID != nil && !personGridIsCurrent {
            snapshotReconciler.reset()
            selection.finish()
            return
        }
        guard collection.content != .failed else {
            phase = .collectionFailed
            return
        }
        guard let photos = collection.photos, !model.loadState.isLoading else {
            if phase == .collectionFailed { phase = .loading }
            return
        }
        let collectionID = collection.route.smartCollection
        await snapshotReconciler.prepareAndPublish {
            let library = model.snapshot
            let worker = Task.detached(priority: .userInitiated) { () -> TimelineSnapshot? in
                guard !Task.isCancelled else { return nil }
                let items = library.items(withUIDs: photos)
                guard !Task.isCancelled else { return nil }
                let members = collectionID.map { id in items.filter(id.allowsMember) } ?? items
                return TimelineSnapshot(trustingOrderOf: members)
            }
            let shown = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard filter.personID == nil || (personGridIsCurrent && self.collection?.photos == photos) else {
                return nil
            }
            return shown
        } onPublish: {
            if filter.personID != nil {
                selection.selected = TimelineSnapshot.retainedSelection(selection.selected, in: snapshot)
            }
            phase = .loaded
        }
    }

    private func stillShowsPersonPhotos(_ photos: Set<PhotoUID>) -> Bool {
        personGridIsCurrent && photos.allSatisfy { snapshot.index(of: $0) != nil }
    }

    private func open(_ item: PhotoItem) {
        guard personGridIsCurrent else { return }
        let items = displayedItems
        let index: Int?
        if pendingTrash.isEmpty {
            index = snapshot.index(of: item.uid).map { snapshot.count - 1 - $0 }  // O(1)
        } else {
            index = items.firstIndex { $0.uid == item.uid }
        }
        guard let index else { return }
        viewerRouter.presentation = MobileViewerPresentation(
            index: index,
            items: items,
            context: ViewerCollectionContext(filter: filter)
        )
    }

    /// Selected photos of this route, including photos deleted before upload.
    private func routeItems(_ uids: Set<PhotoUID>) -> [PhotoItem] {
        snapshot.items(withUIDs: uids) + pendingTrash.items.filter { uids.contains($0.uid) }
    }

    private func isShownForDeletion(_ uid: PhotoUID) -> Bool {
        phase == .loaded && libraryLoadFailure == nil && model.thumbnailFeed != nil
            && viewerRouter.presentation == nil && snapshot.index(of: uid) != nil
    }

    private func requestSelectedTrash() {
        guard phase == .loaded, libraryLoadFailure == nil, model.thumbnailFeed != nil else { return }
        selection.requestTrash(in: model, shownIn: snapshot)
    }

    private func removeContextItems(_ uids: Set<PhotoUID>) {
        // Context actions carry explicit items; they never enter or overwrite selection mode.
        selection.selected.subtract(uids)
        let epoch = snapshotReconciler.epoch
        Task {
            _ = await snapshotReconciler.remove(uids, within: epoch)
        }
    }

    private func reconcileCompletedViewerMutation(_ mutation: MobileViewerMutation) {
        let epoch = snapshotReconciler.epoch
        Task {
            if await snapshotReconciler.remove(
                [mutation.uid], within: epoch,
                withPublication: { update in
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { update() }
                })
            {
                phase = .loaded
            }
        }
    }

    private func startShare() {
        guard let backend = model.backend else { return }
        selection.startShare(
            items: snapshot.items(withUIDs: selection.selected), backend: backend
        )
    }

    private func performTrash(_ request: MobileLibraryModel.TrashRequest) {
        let epoch = snapshotReconciler.epoch
        selection.performTrash(request, in: model) { uids in
            if await snapshotReconciler.remove(uids, within: epoch) {
                phase = .loaded
            }
        }
    }

    private func removeSelectedFromAlbum() {
        guard let albumID, !selection.selected.isEmpty, !isRemovingFromAlbum else { return }
        let uids = snapshot.orderedUIDs(including: selection.selected)
        isRemovingFromAlbum = true
        let epoch = snapshotReconciler.epoch
        Task {
            defer { isRemovingFromAlbum = false }
            do {
                try await model.removeItems(uids, fromAlbum: albumID)
                guard await snapshotReconciler.remove(Set(uids), within: epoch) else { return }
                phase = .loaded
                selection.finish()
            } catch {
                actionErrorTitle = L10n.string("albums.remove_photos_failed_title")
                actionError = L10n.string("albums.remove_photos_failed_message")
            }
        }
    }

    @MainActor private func restoreSelected() {
        let selectedItems = routeItems(selection.selected)
        guard !selectedItems.isEmpty, !isRestoring else { return }
        isRestoring = true
        let epoch = snapshotReconciler.epoch
        Task {
            defer { isRestoring = false }
            do {
                try await model.restoreItems(selectedItems)
                let uids = Set(selectedItems.map(\.uid))
                guard await snapshotReconciler.remove(uids, within: epoch) else { return }
                phase = .loaded
                selection.finish()
            } catch {
                actionErrorTitle = String(localized: "trash.restore_failed_title")
                actionError = String(localized: "trash.restore_failed_message")
            }
        }
    }

    @MainActor private func deleteAlbum() async {
        guard let albumID, !isDeletingAlbum else { return }
        isDeletingAlbum = true
        defer { isDeletingAlbum = false }
        do {
            try await model.deleteAlbum(albumID)
            dismiss()
        } catch {
            actionErrorTitle = L10n.string("albums.delete_failed_title")
            actionError = L10n.string("albums.delete_failed_message")
        }
    }

    @MainActor private func emptyTrash() async {
        guard filter == .trash, !isRouteEmpty, !isEmptyingTrash else { return }
        isEmptyingTrash = true
        let epoch = snapshotReconciler.epoch
        defer { isEmptyingTrash = false }
        do {
            // Photos deleted before upload only leave the list; they stay in Apple Photos.
            try await model.emptyTrash(includesProtonTrash: !snapshot.isEmpty)
            guard epoch == snapshotReconciler.epoch else { return }
            snapshotReconciler.reset()
            phase = .loaded
        } catch {
            emptyPrompt = .failure(error)
        }
    }
}
