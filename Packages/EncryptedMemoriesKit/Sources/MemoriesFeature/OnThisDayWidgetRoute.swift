import Foundation
import OnThisDayWidgetCore
import PhotosCore
import TimelineCore

/// Resolves the widget link that waits in a window's On This Day model (`OnThisDayModel.requestLink`): the photo whose
/// token the link carries, found among the photos the widget shows (`OnThisDayWidgetExporter.cards`). An unknown token,
/// a missing key (switch off, another account, a device without widgets), a day that is not ready in time, an expired
/// link, or a closed library area keeps the area open. The host opens a link only after the app lock let it
/// through, so nothing of the photo is read before.
@MainActor
public enum OnThisDayWidgetRoute {
    /// How long a link waits for the day's memories after a start before it keeps the area open.
    public static let readinessTimeout: Duration = .seconds(10)

    /// The photo of the link that waits in `model`, once; nil keeps the area open. A cancelled wait leaves the link
    /// for the next start of the area's task within the link's lifetime: SwiftUI also cancels the task when it starts
    /// it again, for example when the area's window shows, and the link must not get lost there.
    public static func takePendingPhoto(
        in model: OnThisDayModel, folder: OnThisDayWidgetFolder = OnThisDayWidgetFolder(),
        timeout: Duration = readinessTimeout
    ) async -> PhotoUID? {
        guard let request = model.takeLink() else { return nil }
        let uid = await photo(for: request.token, in: model, folder: folder, timeout: timeout)
        guard !Task.isCancelled else {
            model.releaseLink(request)
            return nil
        }
        guard model.finishLink(request) else { return nil }
        return uid
    }

    private static func photo(
        for token: String, in model: OnThisDayModel, folder: OnThisDayWidgetFolder, timeout: Duration
    ) async -> PhotoUID? {
        guard let keys = await storedKeys(of: folder) else { return nil }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !Task.isCancelled, !isReady(model.content), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard case .ready(let stacks) = model.content else { return nil }
        return OnThisDayWidgetLink.photo(
            for: token, among: OnThisDayWidgetExporter.cards(of: stacks).map(\.uid), keys: keys)
    }

    private static func isReady(_ content: OnThisDayContent) -> Bool {
        if case .ready = content { return true }
        return false
    }

    /// The widget keys, read away from the main actor; nil without a key. A link needs only the key: it never looks up
    /// the folder, so it never opens the group container.
    private nonisolated static func storedKeys(of folder: OnThisDayWidgetFolder) async -> OnThisDayWidgetFolder.Keys? {
        (try? folder.storedKeys()) ?? nil
    }
}
