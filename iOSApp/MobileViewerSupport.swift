import PhotoViewerCore
import PhotosCore
import SwiftUI
import UIKit

enum MobileViewerMotionPolicy {
    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }

    /// The fade that all controls of the viewer share.
    static func chrome(reduceMotion: Bool) -> Animation? {
        animation(.easeInOut(duration: chromeDuration), reduceMotion: reduceMotion)
    }

    static let chromeDuration: TimeInterval = 0.2

    static func duration(_ duration: TimeInterval, reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? 0 : duration
    }
}

/// Geometry of the viewer's bottom safe-area content (the filmstrip rows). The bars themselves are native.
enum MobileViewerBottomLayout {
    static let horizontalPadding: CGFloat = 12

    static func profile(compactLandscape: Bool, sideBySide: Bool) -> ViewerChromeLayoutProfile {
        ViewerChromeLayoutProfile.resolve(sideBySide: sideBySide, compactLandscape: compactLandscape)
    }
}

/// Fades the system bars with the rest of the viewer's controls. Hiding them instead would slide them out and move the
/// safe area, and with it the filmstrip.
struct MobileViewerBarFade: UIViewControllerRepresentable {
    let isVisible: Bool
    let activity: MobileViewerChromeActivity

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        activity.controller = controller
        controller.touches.onChange = { [activity] in activity.isTouching = $0 }
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.isVisible = isVisible
        context.animate { controller.apply() }
    }

    final class Controller: UIViewController {
        var isVisible = true
        let touches = MobileViewerTouchMonitor()

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            view.window?.addGestureRecognizer(touches)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            touches.view?.removeGestureRecognizer(touches)
            touches.forgetTouches()
        }

        func apply() {
            // The bar at the top and the floating bar lie beside the content that holds this view. The floating bar is not
            // the `toolbar` of the controller, and a vertical one lies further out, beside the column of the viewer. The
            // inspector column is no bar: it is narrower than its container.
            var part = navigationController?.view
            let end = splitViewController?.view ?? part?.superview
            while let container = part, container !== end {
                for bar in container.subviews
                where bar.bounds.width == container.bounds.width && !view.isDescendant(of: bar) {
                    // The content fades, not the bar: the system resets the alpha of its bar in every layout, and it counts
                    // a bar at 0 as gone and moves the safe area.
                    bar.subviews.forEach { $0.alpha = isVisible ? 1 : 0 }
                    bar.isUserInteractionEnabled = isVisible
                    bar.accessibilityElementsHidden = !isVisible
                }
                part = container.superview
            }
        }
    }
}

extension View {
    /// A control of the viewer that fades with the bars. A hidden one takes no touch and leaves VoiceOver.
    func viewerChrome(isVisible: Bool) -> some View {
        opacity(isVisible ? 1 : 0).allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
    }
}

/// Prefers resolved media metadata over the timeline hint.
enum MobileViewerMediaRoute {
    static func isVideo(item: PhotoItem, resolvedKind: MediaKind?) -> Bool {
        resolvedKind == .video || (resolvedKind == nil && item.isVideo)
    }
}

/// Names what a viewer share could not prepare. The items are the photos of the shared decision,
/// counted before their files: a Live Photo or the original of an edited photo is one photo.
enum MobileViewerShareFailureText {
    static func message(
        for items: [PhotoItem], expandedSingleSeries: Bool, resolvedKinds: [PhotoUID: MediaKind]
    ) -> String {
        if expandedSingleSeries { return String(localized: "viewer.share_failed_photos") }
        if items.count == 1, let item = items.first,
            MobileViewerMediaRoute.isVideo(item: item, resolvedKind: resolvedKinds[item.uid])
        {
            return String(localized: "viewer.share_failed_video")
        }
        return String(localized: "viewer.share_failed")
    }
}

/// Identifies Live Photo preparation without tying it to changing viewport geometry.
struct MobileLivePhotoMotionTaskID: Equatable {
    let item: PhotoItem
    let isCurrent: Bool
}

#if DEBUG
    private struct MobileViewerDividedTestKey: EnvironmentKey {
        static let defaultValue: Bool? = nil
    }

    private struct MobileViewerShareProbeTestKey: EnvironmentKey {
        static let defaultValue: MobileViewerShareDecisionProbe? = nil
    }

    /// Records the viewer's share decisions so hosted tests can observe them without reaching
    /// into the private selection controller. Production builds inject nothing and record nothing.
    @MainActor
    final class MobileViewerShareDecisionProbe {
        enum Event: Equatable {
            case shared(nodeIDs: [String], failureMessage: String)
            case burstReadFailed(message: String)
            case burstUnsettled
        }

        private(set) var events: [Event] = []

        func record(_ event: Event) { events.append(event) }
    }

    extension EnvironmentValues {
        /// Injects the system arrangement fact for hosted tests; it does not simulate a native fold.
        var mobileViewerIsDividedForTesting: Bool? {
            get { self[MobileViewerDividedTestKey.self] }
            set { self[MobileViewerDividedTestKey.self] = newValue }
        }

        /// Injects the share-decision recorder used by the hosted viewer wiring tests.
        var mobileViewerShareProbeForTesting: MobileViewerShareDecisionProbe? {
            get { self[MobileViewerShareProbeTestKey.self] }
            set { self[MobileViewerShareProbeTestKey.self] = newValue }
        }
    }
#endif
