import Foundation
import OnThisDayWidgetCore
import PhotosCore
import TimelineCore

/// Resolves the widget link that waits in a window's On This Day model (`OnThisDayModel.requestLink`) to the photo whose
/// token the link carries. The widget keeps the photos of a passed day until the app writes the new day, so the token is
/// looked up among the shown day's cards first and then in the whole library without the hidden memories
/// (`OnThisDayModel.linkablePhotos`). A complete library without the photo (deleted, hidden, a token of another widget
/// key) shows "No longer in your library". A missing key (switch off, sign-out, a device without widgets), a day that
/// is not ready in time, an expired link, or a closed library area keeps the area open without a notice. The host opens
/// a link only after the app lock let it through, so nothing of the photo is read before.
@MainActor
public enum OnThisDayWidgetRoute {
    /// How long a link waits for the day's memories after a start before it keeps the area open.
    public static let readinessTimeout: Duration = .seconds(10)

    /// The photo of the link that waits in `model`, once; nil keeps the area open, with the notice when the photo is
    /// gone. A cancelled wait leaves the link for the next start of the area's task within the link's lifetime: SwiftUI
    /// also cancels the task when it starts it again, for example when the area's window shows, and the link must not
    /// get lost there.
    public static func takePendingPhoto(
        in model: OnThisDayModel, folder: OnThisDayWidgetFolder = OnThisDayWidgetFolder(),
        timeout: Duration = readinessTimeout
    ) async -> PhotoUID? {
        guard let request = model.takeLink() else { return nil }
        defer { model.releaseLink(request) }
        guard let keys = await storedKeys(of: folder) else {
            if !Task.isCancelled { _ = model.finishLink(request) }
            return nil
        }

        let deadline = ContinuousClock.now + timeout
        repeat {
            await model.waitForLink(request, timeout: deadline - ContinuousClock.now)
            guard !Task.isCancelled, model.pendingLink() == request else { return nil }
            guard let photos = model.linkablePhotos else { break }
            // Today's cards answer the usual tap at once. Search the complete library away from the main actor.
            let cards = OnThisDayWidgetExporter.cards(of: model.content.stacks).map(\.uid)
            let token = request.token
            var uid = OnThisDayWidgetLink.photo(for: token, among: cards, keys: keys)
            if uid == nil { uid = await photo(for: token, in: photos, keys: keys) }
            guard !Task.isCancelled else { return nil }
            let resolved = finishLookup(of: uid, for: request, in: model)
            if model.pendingLink() != request { return resolved }
        } while ContinuousClock.now < deadline

        _ = model.finishLink(request)
        return nil
    }

    /// Recheck the live library after the asynchronous token lookup used its earlier snapshot.
    static func finishLookup(
        of uid: PhotoUID?, for request: OnThisDayModel.LinkRequest, in model: OnThisDayModel
    ) -> PhotoUID? {
        guard let current = model.linkablePhotos, model.finishLink(request) else { return nil }
        guard let uid, current.contains(uid) else {
            model.showTargetUnavailable()
            return nil
        }
        return uid
    }

    /// The photo of `token` among `photos`, looked up away from the main actor.
    private nonisolated static func photo(
        for token: String, in photos: OnThisDayLinkablePhotos, keys: OnThisDayWidgetFolder.Keys
    ) async -> PhotoUID? {
        OnThisDayWidgetLink.photo(for: token, among: photos.uids, keys: keys)
    }

    /// The widget keys, read away from the main actor; nil without a key. A link needs only the key: it never looks up
    /// the folder, so it never opens the group container.
    private nonisolated static func storedKeys(of folder: OnThisDayWidgetFolder) async -> OnThisDayWidgetFolder.Keys? {
        (try? folder.storedKeys()) ?? nil
    }
}
