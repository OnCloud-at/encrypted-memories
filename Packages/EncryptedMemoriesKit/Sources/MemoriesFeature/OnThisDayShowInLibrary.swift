import PhotosCore
import TimelineCore

/// "Show in Library" for a photo of On This Day: the one step that the area's button and a widget link take. The model
/// closes the area and the grid shows the photo; a photo that left the library shows "No longer in your library".
@MainActor
enum OnThisDayShowInLibrary {
    static func perform(
        _ uid: PhotoUID, model: OnThisDayModel, gridHoldsItem: (PhotoUID) -> Bool, onReveal: (PhotoUID) -> Void
    ) {
        if case .reveal(let uid) = model.reveal(uid, gridHoldsItem: gridHoldsItem(uid)) { onReveal(uid) }
    }
}
