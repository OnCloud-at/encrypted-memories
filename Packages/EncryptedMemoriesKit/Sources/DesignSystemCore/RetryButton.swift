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
    func remoteFailure(
        _ style: RetryButton.Style, retryable: Bool = true, needsNetwork: Bool = true,
        reload: (@MainActor () async -> Void)? = nil
    ) -> some View {
        modifier(OfflineRetry(style: style, needsNetwork: retryable && needsNetwork, reload: reload))
    }

    func reloadWhenOnline(_ reload: @escaping @MainActor () async -> Void) -> some View {
        modifier(OfflineRetry(style: nil, reload: reload))
    }
}

struct OfflineRetry: ViewModifier {
    let style: RetryButton.Style?
    var needsNetwork = true
    let reload: (@MainActor () async -> Void)?
    @State private var waiting = false

    func canProceed(online: Bool) -> Bool { online || !needsNetwork }

    func body(content: Content) -> some View {
        let online = canProceed(online: NetworkMonitor.shared.isOnline)
        Group {
            if online || style == nil {
                content
            } else if style == .prominent {
                OfflineContentUnavailableView()
            } else {
                Text(L10n.string("offline.content_title")).foregroundStyle(.secondary)
            }
        }
        .task(id: online) {
            guard let reload, needsNetwork else { return }
            let resume = waiting && online
            waiting = !online
            if resume && !Task.isCancelled { await reload() }
        }
    }
}
