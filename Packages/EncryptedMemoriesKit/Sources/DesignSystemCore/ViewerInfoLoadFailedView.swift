import PhotosCore
import SwiftUI

/// The state of the viewer's Info panel when the photo details could not be loaded: the native unavailable view with
/// the shared prominent Try again button. The Mac panel and the iOS sheet show the same content and place it
/// themselves.
public struct ViewerInfoLoadFailedView: View {
    private let needsNetwork: Bool
    private let onRetry: () -> Void

    public init(needsNetwork: Bool = true, onRetry: @escaping () -> Void) {
        self.needsNetwork = needsNetwork
        self.onRetry = onRetry
    }

    public var body: some View {
        ContentUnavailableView {
            Label(Self.title, systemImage: Self.systemImage)
        } description: {
            Text(Self.message)
        } actions: {
            RetryButton(.prominent, action: onRetry)
        }
        .remoteFailure(.prominent, needsNetwork: needsNetwork)
    }

    nonisolated static var title: String { L10n.string("infopanel.load_failed_title") }
    nonisolated static var message: String { L10n.string("infopanel.load_failed_message") }
    nonisolated static let systemImage = "exclamationmark.triangle"
}

public extension View {
    func reloadViewerInfo(_ uid: PhotoUID, metadata: Bool, albums: Bool, retry: @escaping () -> Void) -> some View {
        reloadWhenOnline { if albums || (metadata && !uid.isLocalPending) { retry() } }
    }
}
