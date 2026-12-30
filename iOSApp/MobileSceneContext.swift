import Observation
import SwiftUI
import TimelineCore
import UIKit

/// Per-window-scene UI context. It binds presentations and geometry reads to the window that initiated them.
///
/// The account runtime is shared by every window (`MobileAccountRuntime`); this object is the opposite: one
/// instance per scene root, carrying only what belongs to that window. Global key-window lookups through
/// `UIApplication.connectedScenes` would pick an arbitrary window once several are open.
@MainActor
@Observable
final class MobileSceneContext {
    /// Identifies this window for a link that it received.
    let id = UUID()

    /// Settings is a scene-level presentation: the toolbar button and the keyboard command both open it over
    /// whichever tab this window shows.
    var settingsPresented = false
    /// The pages pushed in Settings, so a route can open a page; empty again when Settings closes.
    var settingsPath: [MobileSettingsPage] = []
    /// Settings shows in this window. `settingsPresented` only asks for it: SwiftUI shows no second sheet while
    /// another one is up, so the request alone does not mean that Settings is on screen.
    var settingsVisible = false

    /// On This Day of this window: its own open area, cards and playback; the seen record is the account's.
    let onThisDay: OnThisDayAccountBinding = {
        #if DEBUG
            if MobileUITestLaunch.isRequested {
                return OnThisDayAccountBinding(makeModel: MobileUITestLaunch.makeOnThisDayModel)
            }
        #endif
        return OnThisDayAccountBinding()
    }()

    @ObservationIgnored private(set) weak var window: UIWindow?
    @ObservationIgnored var onWindowChange: ((UIWindow?) -> Void)?

    func attach(window: UIWindow?) {
        self.window = window
        onWindowChange?(window)
    }

    /// A sheet, an alert, a dialog, a full-screen cover or system UI covers this window's content. SwiftUI presents each
    /// of them as a view controller over the root (`UIViewController.presentedViewController`: "The view controller that
    /// is presented by this view controller, or one of its ancestors in the view controller hierarchy."). UIKit posts no
    /// notification for a presentation, so a caller that follows it reads it again.
    var presentsOverContent: Bool {
        window?.rootViewController?.presentedViewController != nil
    }

    /// Settings is the one presentation over this window's content and nothing is presented over it, so a route can
    /// open one of its pages in place.
    var presentsOnlySettings: Bool {
        var depth = 0
        var presenter = window?.rootViewController
        while let presented = presenter?.presentedViewController {
            depth += 1
            presenter = presented
        }
        return Self.presentsOnlySettings(settingsVisible: settingsVisible, presentationDepth: depth)
    }

    /// The rule of `presentsOnlySettings`: Settings shows, not only requested, and it is the one view controller
    /// presented over the root.
    nonisolated static func presentsOnlySettings(settingsVisible: Bool, presentationDepth: Int) -> Bool {
        settingsVisible && presentationDepth == 1
    }

    /// The view controller that presents UIKit-hosted system UI (for example the limited-library picker)
    /// inside this scene, above any sheet the scene already shows.
    var topmostPresenter: UIViewController? {
        guard var presenter = window?.rootViewController else { return nil }
        while let presented = presenter.presentedViewController { presenter = presented }
        return presenter
    }

    /// The scene's top safe-area inset once its window is attached; the historical iPhone default before.
    var topSafeAreaInset: CGFloat {
        window?.safeAreaInsets.top ?? 47
    }
}

/// Keyboard and menu commands act on the focused window scene. `MobileMainTabView` publishes this target
/// through `focusedSceneValue`; the app-level `Commands` read it back and stay disabled without a scene.
struct MobileSceneCommandTarget {
    let selectTab: @MainActor (MobileTab) -> Void
    let find: @MainActor () -> Void
    let openSettings: @MainActor () -> Void
}

extension FocusedValues {
    @Entry var mobileSceneCommands: MobileSceneCommandTarget?
}

extension View {
    /// Reports the hosting window of this view hierarchy to the scene context.
    func mobileSceneWindowAnchor(_ context: MobileSceneContext) -> some View {
        background {
            MobileSceneWindowAnchor(context: context)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct MobileSceneWindowAnchor: UIViewRepresentable {
    let context: MobileSceneContext

    func makeUIView(context representableContext: Context) -> AnchorView {
        let view = AnchorView()
        view.onWindowChange = { [weak context] window in context?.attach(window: window) }
        return view
    }

    func updateUIView(_ view: AnchorView, context representableContext: Context) {
        view.onWindowChange = { [weak context] window in context?.attach(window: window) }
        context.attach(window: view.window)
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: ()) {
        view.onWindowChange = nil
    }

    final class AnchorView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }
}
