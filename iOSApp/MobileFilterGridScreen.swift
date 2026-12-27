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
    @State private var projectedPersonPhotos: Set<PhotoUID>?
    private var personGridIsCurrent: Bool {
        guard filter.personID != nil else { return true }
        guard let projectedPersonPhotos, let photos = collection?.photos else { return false }
        return projectedPersonPhotos.isSubset(of: photos)
    }
    @State private var smartCollections = SmartCollectionModel()
    @State private var selection = MobileGridSelectionController()
    @State private var gridProxy = GridProxy<PhotoUID>()
    @State private var contextMenu = MobileGridContextMenuController()
    @State private var confirmEmptyTrash = false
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
        case failed(String)

        var isFailure: Bool {
            if case .failed = self { true } else { false }
        }
    }

    /// The open smart collection; nil on every other route.
    private var collection: ShownSmartCollection? {
        if let id = filter.personID { return people?.collection(for: id) ?? .init(route: filter, content: .loading) }
        return filter.smartCollection.map(smartCollections.collection)
    }

    /// What a smart collection shows depends on its photos and on the library that holds them.
    private struct CollectionSource: Equatable {
        let collection: ShownSmartCollection
        let libraryRevision: UInt64
        let isLibraryLoading: Bool
    }

    private var collectionSource: CollectionSource? {
        collection.map {
            CollectionSource(
                collection: $0, libraryRevision: model.timelineRevision, isLibraryLoading: model.loadState.isLoading)
        }
    }

    var body: some View {
        alertContent
            .mobileGridContextMenu(contextMenu, model: model, shown: gridActionIDs, onRemoved: removeContextItems)
            .task(id: filter) {
                if filter.personID != nil { return await load() }
                guard let id = filter.smartCollection else {
                    snapshotReconciler.reset()
                    return await load()
                }
                // A return to this screen keeps what it showed; only a dropped publication is missing.
                await load()
                await smartCollections.follow(id, in: model.smartSearch)
            }
            .onChange(of: collectionSource) { _, source in
                if source != nil { Task { await load() } }
            }
            .onChange(of: viewerRouter.completedMutation) { _, mutation in
                guard let mutation, snapshot.index(of: mutation.uid) != nil else { return }
                reconcileCompletedViewerMutation(mutation)
            }
            .onChange(of: networkMonitor.didRecentlyRestoreConnection) { _, restored in
                guard restored, phase.isFailure else { return }
                Task { await load() }
            }
            .onDisappear {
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

    @ViewBuilder private var gridContent: some View {
        if collection != nil, model.snapshot.isEmpty, let failure = model.loadState.failure {
            // Without the library, nobody knows which photos the collection holds.
            LibraryLoadErrorView(message: failure.message, retryable: failure.retryable) {
                Task { await model.retry() }
            }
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
        case .failed where filter.personID != nil:
            ContentUnavailableView {
                Label(L10n.string("people.unavailable"), systemImage: "person.2")
            }
        case .failed where collection != nil:
            LibraryLoadErrorView {
                guard let id = filter.smartCollection else { return }
                Task { await smartCollections.refresh(id, in: model.smartSearch) }
            }
        case .failed(let message):
            ContentUnavailableView {
                Label(String(localized: "albums.detail_load_failed"), systemImage: "exclamationmark.icloud")
            } description: {
                Text(message)
            } actions: {
                RetryButton(.prominent) { Task { await load() } }
            }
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
                    proxy: gridProxy,
                    onOpenPhoto: open,
                    onToggleSelection: toggleSelectionHandler,
                    onSelectionChanged: filter.isReadOnly ? nil : { selection.replace(with: $0) },
                    dragOutProvider: model.backend,
                    onDragOutFailed: {
                        actionErrorTitle = L10n.string("dragout.error.title")
                        actionError = $0.localizedMessage
                    },
                    additionalActions: { items in
                        guard let people else { return [] }
                        return people.actions(for: Set(items.map(\.uid)), shown: gridActionIDs).map {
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
                            action, items: items, model: model, router: viewerRouter, shown: gridActionIDs,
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
            .mobileSelectionAlerts(selection: selection, onConfirmTrash: performTrash)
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
            .alert(L10n.string("trash.empty_title"), isPresented: $confirmEmptyTrash) {
                Button(L10n.string("trash.empty_confirm"), role: .destructive) {
                    Task { await emptyTrash() }
                }
                Button(L10n.string("action.cancel"), role: .cancel) {}
            } message: {
                Text(L10n.string("trash.empty_message"))
            }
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
                Button(L10n.string("albums.move_photos_to_trash"), role: .destructive) {
                    selection.requestTrash(in: model, shown: visibleSelection)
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
                    model: people, selection: visibleSelection,
                    shown: gridActionIDs
                ) {
                    selection.finish()
                }
                .mobileSelectionItemVisibility(selection.isSelecting)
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
                .disabled(visibleSelection.isEmpty || selection.isBusy || isRestoring)
                .accessibilityLabel(String(localized: "trash.restore_a11y"))
                .mobileSelectionItemVisibility(selection.isSelecting)
            }
            .sharedBackgroundVisibility(selection.isSelecting ? .automatic : .hidden)
            .mobileVisibilityPriority(.high)
        } else if !filter.isReadOnly {
            MobileSelectionToolbarItems(
                selection: selection, visibleSelection: visibleSelection,
                canAddToAlbum: model.albumActions?.canAddPhotos == true,
                isTrashBusy: isRemovingFromAlbum,
                showAlbumPicker: $showAlbumPicker,
                onShare: startShare,
                onTrash: {
                    if albumID == nil {
                        selection.requestTrash(in: model, shown: visibleSelection)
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
            photoUIDs: snapshot.orderedUIDs(including: visibleSelection),
            shown: gridActionIDs, regularPresentation: regularPresentation,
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
        } else if filter == .trash, isEmptyingTrash {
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
                    confirmEmptyTrash = true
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
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Shows the photos of the collection that the library holds. Without the library nothing is known yet.
    private func show(_ collection: ShownSmartCollection) async {
        if filter.personID != nil && !personGridIsCurrent {
            snapshotReconciler.reset()
            projectedPersonPhotos = nil
            phase = collection.content == .failed ? .failed("") : .loading
        }
        guard collection.content != .failed else {
            phase = .failed("")
            return
        }
        guard let photos = collection.photos, !model.loadState.isLoading else {
            if phase.isFailure { phase = .loading }
            return
        }
        let token = snapshotReconciler.beginLoad()
        let library = model.snapshot
        let shown = await Task.detached(priority: .userInitiated) {
            TimelineSnapshot(trustingOrderOf: library.items(withUIDs: photos))
        }.value
        guard !Task.isCancelled, filter.personID == nil || self.collection?.photos == photos,
            snapshotReconciler.publishLoaded(shown, token: token)
        else { return }
        if filter.personID != nil {
            projectedPersonPhotos = photos
            if photos.isEmpty {
                selection.finish()
            } else {
                selection.selected.formIntersection(photos)
            }
        }
        phase = .loaded
    }

    private var visibleSelection: Set<PhotoUID> { gridActionIDs(selection.selected) }

    private func gridActionIDs(_ ids: Set<PhotoUID>) -> Set<PhotoUID> {
        guard phase == .loaded, personGridIsCurrent else { return [] }
        return gridProxy.actionIDs(ids) { uid in
            snapshot.index(of: uid) != nil || pendingTrash.items.contains { $0.uid == uid }
        }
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
            items: snapshot.items(withUIDs: visibleSelection), backend: backend
        )
    }

    private func performTrash(_ request: MobileLibraryModel.TrashRequest) {
        let epoch = snapshotReconciler.epoch
        selection.performTrash(request, in: model, shown: gridActionIDs) { uids in
            if await snapshotReconciler.remove(uids, within: epoch) {
                phase = .loaded
            }
        }
    }

    private func removeSelectedFromAlbum() {
        guard let albumID, !visibleSelection.isEmpty, !isRemovingFromAlbum else { return }
        let uids = snapshot.orderedUIDs(including: visibleSelection)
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
        let selectedItems = routeItems(visibleSelection)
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
            actionErrorTitle = L10n.string("trash.empty_failed_title")
            actionError = L10n.string(dynamicKey: RecentlyDeletedEmptying.failureMessageKey(for: error))
        }
    }
}
