import PhotoViewerCore
import PhotosCore
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// Play or pause and the skips, over the middle of a video.
struct MobileVideoPlaybackButtons: View {
    let transport: ViewerVideoTransport

    var body: some View {
        ZStack {
            // The dimming keeps the white controls readable over a bright picture, like in the system player.
            Color.black.opacity(0.3).allowsHitTesting(false)
            // One group, so VoiceOver reads the three buttons in a row.
            buttons.accessibilityElement(children: .contain)
        }
        .environment(\.colorScheme, .dark)
    }

    private var buttons: some View {
        GlassEffectContainer {
            HStack(spacing: 28) {
                button("gobackward.10", label: String(localized: "viewer.video_skip_back_a11y"), side: 52) {
                    transport.skip(by: -10)
                }
                button(
                    transport.isPlaying ? "pause.fill" : "play.fill",
                    label: transport.isPlaying
                        ? L10n.string("viewer.video_pause_a11y") : String(localized: "viewer.video_play_a11y"),
                    side: 72, action: transport.togglePlayback
                )
                .opacity(transport.isLoading ? 0 : 1)
                button("goforward.10", label: String(localized: "viewer.video_skip_forward_a11y"), side: 52) {
                    transport.skip(by: 10)
                }
            }
        }
    }

    private func button(
        _ symbol: String, label: String, side: CGFloat, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: side * 0.42, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: side, height: side)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
    }
}

/// The one loading indicator of a video page. It stays while the controls are hidden, and it leaves out a wait that is
/// too short to notice.
struct MobileVideoLoadingIndicator: View {
    let isLoading: Bool

    var body: some View {
        if isLoading {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
                .allowsHitTesting(false)
                .accessibilityLabel(Text("viewer.video_loading_a11y"))
                .transition(
                    .asymmetric(
                        insertion: .opacity.animation(.easeIn(duration: 0.2).delay(0.3)),
                        removal: .opacity.animation(.easeOut(duration: 0.1))))
        }
    }
}

/// The time line of a video. It follows the clock of the player with the display, so it moves without steps.
struct MobileVideoTimeline: View {
    static let height: CGFloat = 44

    let transport: ViewerVideoTransport
    let isVisible: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isVisible || !transport.isRunning)) { _ in
            let time = transport.currentTime
            let duration = transport.duration
            HStack(spacing: 12) {
                Text(Self.timestamp(time))
                Slider(
                    value: Binding(get: { min(time, max(duration, 0.1)) }, set: transport.seek(to:)),
                    in: 0...max(duration, 0.1), onEditingChanged: transport.setScrubbing
                )
                .sliderThumbVisibility(.hidden)
                .tint(.white)
                .accessibilityLabel(Text("viewer.video_position_a11y"))
                .accessibilityValue(Text(verbatim: "\(Self.timestamp(time)) / \(Self.timestamp(duration))"))
                Text(verbatim: "−" + Self.timestamp(max(0, duration.rounded(.down) - time.rounded(.down))))
            }
            .font(.footnote.monospacedDigit())
            .lineLimit(1)
        }
        .disabled(transport.duration == 0)
        .padding(.horizontal, 16)
        .frame(height: Self.height)
        .glassEffect(in: .capsule)
        .environment(\.colorScheme, .dark)
    }

    private static func timestamp(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded(.down))
            .formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

/// What the person does in the viewer, apart from its taps on the media.
@MainActor
@Observable
final class MobileViewerChromeActivity {
    var isTouching = false
    @ObservationIgnored weak var controller: UIViewController?

    /// An open menu, sheet or alert counts as one of the controls.
    var hasPresentation: Bool { controller?.presentedViewController != nil }
}

/// Reports the fingers on the window and never takes a touch from another recognizer.
final class MobileViewerTouchMonitor: UIGestureRecognizer {
    var onChange: (Bool) -> Void = { _ in }
    private var active: Set<UITouch> = [] {
        didSet { if active.isEmpty != oldValue.isEmpty { onChange(!active.isEmpty) } }
    }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { active.formUnion(touches) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { end(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { end(touches) }
    override func canBePrevented(by preventing: UIGestureRecognizer) -> Bool { false }
    override func canPrevent(_ prevented: UIGestureRecognizer) -> Bool { false }

    /// A recognizer that left the window hears nothing about the end of its touches.
    func forgetTouches() { active = [] }

    private func end(_ touches: Set<UITouch>) {
        active.subtract(touches)
        if active.isEmpty { state = .failed }
    }
}

/// Hides the controls of a running video after a while. It is its own view, so a touch or the playback state does not
/// evaluate the whole viewer.
struct MobileViewerIdleHide: View {
    let transport: ViewerVideoTransport
    let activity: MobileViewerChromeActivity
    let showsInfo: Bool
    let hide: () -> Void

    @Environment(\.accessibilityVoiceOverEnabled) private var usesVoiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var usesSwitchControl

    var body: some View {
        let hides = ViewerChromeIdlePolicy.hidesControls(
            isVideoRunning: transport.isRunning, isTouching: activity.isTouching, showsInfo: showsInfo,
            usesAssistiveNavigation: usesVoiceOver || usesSwitchControl)
        Color.clear.task(id: hides) {
            guard hides else { return }
            repeat {
                try? await Task.sleep(for: ViewerChromeIdlePolicy.delay)
            } while !Task.isCancelled && activity.hasPresentation
            // The video can fail in the moment in which the time ends. Its page then needs the controls.
            if !Task.isCancelled, transport.isRunning { hide() }
        }
    }
}
