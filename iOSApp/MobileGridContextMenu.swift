import AlbumsFeature
import Observation
import PhotoViewerCore
import PhotosCore
import SwiftUI

/// Presentation of existing library operations, independent of selection mode.
@MainActor @Observable final class MobileGridContextMenuController {
    struct Items: Identifiable {
        let id = UUID()
        let photos: [PhotoItem]
    }

    var albumItems: Items?
    var trashItems: MobileLibraryModel.TrashRequest?
    var error: String?
    /// Outcome of a completed Save to Library request.
    var notice: String?
    private(set) var isBusy = false

    func actions(
        for items: [PhotoItem], model: MobileLibraryModel,
        context: ViewerCollectionContext = .library, albumID: String? = nil
    ) -> [PhotoContextMenuAction] {
        let uids = Set(items.map(\.uid))
        if context == .sharedAlbum {
            return PhotoContextMenuPolicy.sharedAlbumActions(
                itemCount: items.count, canSave: model.backend != nil && !isBusy)
        }
        return PhotoContextMenuPolicy.actions(
            itemCount: items.count, isTrash: context == .trash,
            canMutate: model.backend != nil && !isBusy,
            canFavorite: model.favoriteMutationsInFlight.isDisjoint(with: uids),
            allFavorited: uids.isSubset(of: model.displayedFavoriteUIDs),
            canAddToAlbum: model.albumActions?.canAddPhotos == true,
            canRemoveFromAlbum: albumID != nil)
    }

    func perform(
        _ action: PhotoContextMenuAction, items: [PhotoItem], model: MobileLibraryModel,
        router: MobileViewerRouter, shown: (Set<PhotoUID>) -> Set<PhotoUID>,
        context: ViewerCollectionContext = .library,
        albumID: String? = nil, onRemoved: @escaping (Set<PhotoUID>) -> Void = { _ in }
    ) {
        let uids = shown(Set(items.map(\.uid)))
        guard !uids.isEmpty, !isBusy || action == .information else { return }
        let items = items.filter { uids.contains($0.uid) }
        switch action {
        case .copy, .share:
            break  // Owned by the common UIKit item-provider path.
        case .addToAlbum:
            albumItems = Items(photos: items)
        case .information:
            router.presentation = MobileViewerPresentation(
                index: 0, items: items, context: context, showsInfoInitially: true)
        case .trash:
            trashItems = model.prepareTrash(uids)
        case .favorite, .unfavorite:
            isBusy = true
            Task {
                defer { isBusy = false }
                if !(await model.toggleFavorite(uids)) { error = L10n.string("selection.favorite_failed") }
            }
        case .restore:
            mutate(failure: String(localized: "trash.restore_failed_message"), removed: uids, onRemoved: onRemoved) {
                try await model.restoreItems(items)
            }
        case .saveToLibrary:
            isBusy = true
            Task {
                defer { isBusy = false }
                let result = await model.saveToLibrary(items.map(\.uid))
                notice = result?.message ?? L10n.string("library.save_to_library_failed")
            }
        case .removeFromAlbum:
            guard let albumID else { return }
            mutate(failure: L10n.string("albums.remove_photos_failed_message"), removed: uids, onRemoved: onRemoved) {
                try await model.removeItems(items.map(\.uid), fromAlbum: albumID)
            }
        }
    }

    func confirmTrash(
        _ request: MobileLibraryModel.TrashRequest, model: MobileLibraryModel,
        shown: @escaping (Set<PhotoUID>) -> Set<PhotoUID>, onRemoved: @escaping (Set<PhotoUID>) -> Void
    ) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let removed = try await model.trashItems(request, shown: shown)
                if !removed.isEmpty { onRemoved(removed) }
            } catch {
                self.error = L10n.string("selection.trash_failed")
            }
        }
    }

    private func mutate(
        failure: String, removed: Set<PhotoUID>, onRemoved: @escaping (Set<PhotoUID>) -> Void,
        action: @escaping @MainActor () async throws -> Void
    ) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await action()
                onRemoved(removed)
            } catch {
                self.error = failure
            }
        }
    }
}

private struct MobileGridContextMenuPresentation: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Bindable var controller: MobileGridContextMenuController
    let model: MobileLibraryModel
    let shown: (Set<PhotoUID>) -> Set<PhotoUID>
    let onRemoved: (Set<PhotoUID>) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(item: $controller.albumItems) { payload in
                MobileAlbumDestinationPicker(
                    model: model, photoUIDs: payload.photos.map(\.uid), shown: shown,
                    regularPresentation: AlbumPresentationTraits.usesRegularSizing(
                        horizontal: horizontalSizeClass, vertical: verticalSizeClass),
                    onCompleted: { controller.albumItems = nil })
            }
            .alert(
                String(localized: "viewer.trash_title"),
                isPresented: Binding(
                    get: { controller.trashItems != nil },
                    set: { if !$0 { controller.trashItems = nil } }
                ), presenting: controller.trashItems
            ) { payload in
                Button(String(localized: "viewer.trash_confirm"), role: .destructive) {
                    controller.confirmTrash(payload, model: model, shown: shown, onRemoved: onRemoved)
                }
                Button(L10n.string("action.cancel"), role: .cancel) { controller.trashItems = nil }
            } message: { _ in
                Text(String(localized: "viewer.trash_message"))
            }
            .alert(
                controller.error ?? "",
                isPresented: Binding(
                    get: { controller.error != nil }, set: { if !$0 { controller.error = nil } }
                )
            ) {
                Button(L10n.string("action.ok"), role: .cancel) { controller.error = nil }
            }
            .alert(
                controller.notice ?? "",
                isPresented: Binding(
                    get: { controller.notice != nil }, set: { if !$0 { controller.notice = nil } }
                )
            ) {
                Button(L10n.string("action.ok"), role: .cancel) { controller.notice = nil }
            }
    }
}

extension View {
    func mobileGridContextMenu(
        _ controller: MobileGridContextMenuController, model: MobileLibraryModel,
        shown: @escaping (Set<PhotoUID>) -> Set<PhotoUID>, onRemoved: @escaping (Set<PhotoUID>) -> Void = { _ in }
    ) -> some View {
        modifier(
            MobileGridContextMenuPresentation(controller: controller, model: model, shown: shown, onRemoved: onRemoved))
    }
}
