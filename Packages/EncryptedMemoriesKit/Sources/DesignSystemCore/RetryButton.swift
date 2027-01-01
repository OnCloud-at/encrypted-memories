import PhotosCore
import SwiftUI

/// The one Retry action of macOS, iOS and iPadOS, titled "Try again". `.prominent` is the main action of an empty or
/// error state; `.compact` is a small text button inside a row, a note or a banner; `.system` leaves the drawing to a
/// toolbar or a sheet header. Every style uses the same title. An alert builds its actions from `Button` values, so an
/// alert uses a plain `Button(RetryButton.title)` instead of this view.
public struct RetryButton: View {
    public enum Style: Sendable {
        /// The primary action below an empty or error state.
        case prominent
        /// A small text button inside a row, a note or a banner.
        case compact
        /// A button that a toolbar or a sheet header draws in its own style.
        case system
    }

    /// The single title of every Retry action.
    public nonisolated static var title: String { L10n.string("action.retry") }

    public nonisolated static func waitsForConnection(retryable: Bool, needsNetwork: Bool, online: Bool) -> Bool {
        retryable && needsNetwork && !online
    }

    private let style: Style
    private let action: () -> Void

    public init(_ style: Style, action: @escaping () -> Void) {
        self.style = style
        self.action = action
    }

    public var body: some View {
        let button = Button(Self.title, action: action)
        switch style {
        case .prominent:
            button
                .buttonStyle(.glassProminent)
                .tint(ProtonColor.primary)
        case .compact:
            // iPhone and iPad keep the automatic style: inside a list it leaves the whole row tappable, elsewhere it
            // draws as tinted text. The Mac's automatic style is a push button, so the Mac draws borderless text.
            #if os(macOS)
                button
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .font(.footnote)
                    .tint(ProtonColor.primary)
            #else
                // At least 44 pt high, so the small text stays easy to tap. Inside a list a tap anywhere in the row
                // still retries; a row that also holds a message grows by the extra height of the button.
                Button(action: action) {
                    Text(Self.title)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .controlSize(.small)
                .font(.footnote)
                .tint(ProtonColor.primary)
            #endif
        case .system:
            button
        }
    }
}

public extension View {
    func retryViewerInfoOnConnectionReturn(
        uid: PhotoUID, generation: UInt64 = 0, metadata: ConnectionLossWait.RestorationToken?,
        memberships: ConnectionLossWait.RestorationToken?,
        retry: @escaping @MainActor (ViewerInfoRead) async -> Void
    ) -> some View {
        retryOnConnectionReturn(
            .metadata, uid: uid, generation: generation,
            after: ViewerInfoRead.metadata.reconnectAfter(metadata: metadata, memberships: memberships), retry: retry
        )
        .retryOnConnectionReturn(
            .memberships, uid: uid, generation: generation,
            after: ViewerInfoRead.memberships.reconnectAfter(metadata: metadata, memberships: memberships),
            retry: retry)
    }

    private func retryOnConnectionReturn(
        _ read: ViewerInfoRead, uid: PhotoUID, generation: UInt64, after token: ConnectionLossWait.RestorationToken?,
        retry: @escaping @MainActor (ViewerInfoRead) async -> Void
    ) -> some View {
        task(id: ViewerInfoRead.taskID(uid: uid, after: token, generation: generation)) {
            guard let token, await ConnectionLossWait.shared.waitForRestoration(after: token), !Task.isCancelled
            else { return }
            await retry(read)
        }
    }

    @ViewBuilder func remoteFailure(
        _ style: RetryButton.Style, retryable: Bool = true, needsNetwork: Bool = true
    ) -> some View {
        let online = NetworkMonitor.shared.canAttemptRequest
        if !RetryButton.waitsForConnection(retryable: retryable, needsNetwork: needsNetwork, online: online) {
            self
        } else if style == .prominent {
            ContentUnavailableView(L10n.string("offline.content_title"), systemImage: "bolt.slash")
        } else {
            Text(L10n.string("offline.content_title")).foregroundStyle(.secondary)
        }
    }
}

/// Each Info read owns its wait and only replaces its own result when the connection comes back.
public enum ViewerInfoRead: Sendable {
    case metadata
    case memberships

    private struct TaskID: Equatable {
        let uid: PhotoUID
        let token: ConnectionLossWait.RestorationToken?
        let generation: UInt64
    }

    package static func taskID(
        uid: PhotoUID, after token: ConnectionLossWait.RestorationToken?, generation: UInt64
    ) -> some Equatable {
        TaskID(uid: uid, token: token, generation: generation)
    }

    package func reconnectAfter(
        metadata: ConnectionLossWait.RestorationToken?, memberships: ConnectionLossWait.RestorationToken?
    ) -> ConnectionLossWait.RestorationToken? {
        switch self {
        case .metadata: metadata
        case .memberships: memberships
        }
    }
}
