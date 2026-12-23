import DesignSystemCore
import MediaCacheUIKitAdapter
import PhotoViewerCore
import PhotosCore
import SwiftUI
import UploadCore
import UploadFeature

/// The Duplicates screen on iPhone and iPad: the shared `ExactDuplicatesView` with the Merge All toolbar button. A tap
/// on a photo opens the shared viewer with the photos of its group: with the merge tools for identical copies, and with
/// Move to Trash for the copies of a review list.
struct MobileDuplicatesScreen: View {
    let model: ExactDuplicatesModel
    /// The shared thumbnail feed of the library. The thumbnails come from its bounded decoded tier.
    let feed: UIKitThumbnailFeed?
    @Environment(MobileLibraryModel.self) private var libraryModel
    @Environment(MobileViewerRouter.self) private var viewerRouter
    @State private var confirmsMergeAll = false
    @State private var route = ExactDuplicatesRoute()

    /// Three copies side by side fit an iPhone list row; a larger group scrolls.
    private static let tile = ExactDuplicateTileLayout(side: 104, cornerRadius: 10)

    var body: some View {
        let snapshot = libraryModel.snapshot
        ExactDuplicatesView(
            model: model, route: $route, confirmsMergeAll: $confirmsMergeAll, accent: ProtonColor.primary,
            tile: Self.tile, item: { snapshot.item(for: $0) },
            thumbnails: ExactDuplicateThumbnails(feedCore: feed?.feedCore),
            libraryRevision: libraryModel.timelineRevision, onOpen: openPhoto
        )
        .mobileNavigationTitle(L10n.string("duplicates.title"))
        .toolbar {
            if route.offersMergeAll(of: model) {
                ToolbarItem(placement: .topBarTrailing) {
                    ExactDuplicatesMergeAllButton(
                        model: model, list: route.shown(of: model), item: { snapshot.item(for: $0) },
                        libraryRevision: libraryModel.timelineRevision, confirms: $confirmsMergeAll)
                }
            }
        }
    }

    /// Opens `uid` with the other photos of its group that the library shows.
    private func openPhoto(_ uid: PhotoUID, groupID: String, in list: ExactDuplicateReviewList?) {
        let snapshot = libraryModel.snapshot
        let item = { (uid: PhotoUID) in snapshot.item(for: uid) }
        let opened =
            if let list {
                model.viewerItems(opening: uid, in: list, groupID: groupID, item: item)
            } else {
                model.viewerItems(opening: uid, inGroup: groupID, item: item)
            }
        guard let opened else { return }
        viewerRouter.presentation = MobileViewerPresentation(
            index: opened.index, items: opened.items, context: .library,
            duplicateGroup: list == nil ? MobileDuplicateViewerGroup(model: model) : nil)
    }
}
