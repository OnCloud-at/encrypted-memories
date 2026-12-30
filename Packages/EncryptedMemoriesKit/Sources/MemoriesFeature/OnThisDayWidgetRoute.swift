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

    /// What a link names once the memories are ready.
    private enum Resolution {
        /// The photo of the token.
        case photo(PhotoUID)
        /// The complete library has no photo with the token that On This Day shows.
        case gone
        /// The token cannot be checked: no key, or the memories are not ready in time.
        case unknown
    }

    /// The photo of the link that waits in `model`, once; nil keeps the area open, with the notice when the photo is
    /// gone. A cancelled wait leaves the link for the next start of the area's task within the link's lifetime: SwiftUI
    /// also cancels the task when it starts it again, for example when the area's window shows, and the link must not
    /// get lost there.
    public static func takePendingPhoto(
        in model: OnThisDayModel, folder: OnThisDayWidgetFolder = OnThisDayWidgetFolder(),
        timeout: Duration = readinessTimeout
    ) async -> PhotoUID? {
        guard let request = model.takeLink() else { return nil }
        let resolution = await resolve(request, in: model, folder: folder, timeout: timeout)
        guard !Task.isCancelled else {
            model.releaseLink(request)
            return nil
        }
        guard model.finishLink(request) else { return nil }
        switch resolution {
        case .photo(let uid):
            return acceptResolvedPhoto(uid, in: model)
        case .gone:
            model.showTargetUnavailable()
            return nil
        case .unknown:
            return nil
        }
    }

    /// Recheck the live library after the asynchronous token lookup used its earlier snapshot.
    static func acceptResolvedPhoto(_ uid: PhotoUID, in model: OnThisDayModel) -> PhotoUID? {
        guard let current = model.linkablePhotos else { return nil }
        guard current.contains(uid) else {
            model.showTargetUnavailable()
            return nil
        }
        return uid
    }

    private static func resolve(
        _ request: OnThisDayModel.LinkRequest, in model: OnThisDayModel,
        folder: OnThisDayWidgetFolder, timeout: Duration
    ) async -> Resolution {
        guard let keys = await storedKeys(of: folder) else { return .unknown }
        await model.waitForLink(request, timeout: timeout)
        guard !Task.isCancelled, model.pendingLink() == request, let photos = model.linkablePhotos
        else { return .unknown }
        let token = request.token
        // The shown day's cards answer a tap on today's widget at once; only a photo of another card or day needs the
        // whole library, which takes about a microsecond per photo away from the main actor.
        let cards = OnThisDayWidgetExporter.cards(of: model.content.stacks).map(\.uid)
        if let uid = OnThisDayWidgetLink.photo(for: token, among: cards, keys: keys) { return .photo(uid) }
        return await photo(for: token, in: photos, keys: keys).map(Resolution.photo) ?? .gone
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
