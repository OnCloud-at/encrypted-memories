import DesignSystemCore
import MediaCache
import PhotosCore
import SwiftUI
import UploadCore
import UploadFeature

/// The Duplicates route on macOS: the shared `ExactDuplicatesView` under the window toolbar, which owns the switch between
/// the lists and Merge All.
struct MacDuplicatesView: View {
    let model: ExactDuplicatesModel
    let thumbnailFeed: ThumbnailFeed
    /// The height of the window toolbar that floats over this view.
    let topInset: CGFloat
    @Binding var route: ExactDuplicatesRoute
    @Binding var confirmsMergeAll: Bool
    /// The photo once the library shows it, so the viewer can open it.
    let item: (PhotoUID) -> PhotoItem?
    /// Changes when the library shows other photos; `item` reads a library that is not observed.
    let libraryRevision: UInt64
    /// Opens a photo and the ID of its group in the viewer, with the review list of the group.
    let onOpen: (PhotoUID, String, ExactDuplicateReviewList?) -> Void

    /// A fixed, comfortable thumbnail size: a wide window adds margins, not larger photos.
    private static let tile = ExactDuplicateTileLayout(side: 132, cornerRadius: 6)

    var body: some View {
        // The thumbnails come from the bounded decoded tier of the shared feed; the screen keeps none of its own.
        ExactDuplicatesView(
            model: model, route: $route, confirmsMergeAll: $confirmsMergeAll, accent: .accentColor, tile: Self.tile,
            item: item, thumbnails: ExactDuplicateThumbnails(feedCore: thumbnailFeed.feedCore),
            libraryRevision: libraryRevision, onOpen: onOpen
        )
        .contentMargins(.top, topInset, for: .scrollContent)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .librarySurfaceBackground()
    }
}
