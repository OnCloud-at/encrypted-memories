import SwiftUI

/// The On This Day picture under every state of the Home Screen and desktop widget: a gradient of the app's two brand
/// colours. The calendar mark of the On This Day area belongs to it, but the content lays the mark out next to its
/// text (`OnThisDayWidgetMark`), so that text never lies on the mark. Built only from a gradient and an SF Symbol and
/// never redacted, so neither the placeholder nor the privacy redaction can leave the widget empty.
public struct OnThisDayWidgetArtwork: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public init() {}

    public var body: some View {
        OnThisDayWidgetArtworkFill(isDark: colorScheme == .dark, increasedContrast: colorSchemeContrast == .increased)
    }
}

/// The artwork for one appearance; a separate view so that a test can draw each appearance.
struct OnThisDayWidgetArtworkFill: View {
    let isDark: Bool
    let increasedContrast: Bool

    /// `ProtonColor.primary` and `ProtonColor.brandMark` of the design system, which the widget extension does not
    /// link; a test keeps the values equal.
    static let primary = Color(.sRGB, red: 0x6D / 255, green: 0x4A / 255, blue: 0xFF / 255)
    static let brandMark = Color(.sRGB, red: 0x4F / 255, green: 0x9F / 255, blue: 0xA7 / 255)

    /// Black over the gradient, so that white text keeps a contrast of at least 4.5:1 on every pixel of the gradient,
    /// also at its light teal end: 0.2 in light mode, more in dark mode against glare, and more with Increase
    /// Contrast.
    var dimming: Double { (isDark ? 0.3 : 0.2) + (increasedContrast ? 0.15 : 0) }

    var body: some View {
        LinearGradient(colors: [Self.primary, Self.brandMark], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(Color.black.opacity(dimming))
            .unredacted()
            .accessibilityHidden(true)
    }
}

/// The calendar mark of the artwork: the On This Day symbol in translucent white, at most `maxSide` points, never
/// redacted. It shrinks when its text needs the room.
struct OnThisDayWidgetMark: View {
    let maxSide: CGFloat

    /// The side of the mark as a share of the shorter side of the content, and its opacity.
    static let share: CGFloat = 0.56
    static let opacity: Double = 0.22

    var body: some View {
        Image(systemName: "calendar")
            .resizable()
            .scaledToFit()
            .foregroundStyle(.white.opacity(Self.opacity))
            .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.mark: $0] }
            .frame(maxWidth: maxSide, maxHeight: maxSide, alignment: .bottomTrailing)
            .unredacted()
            .accessibilityHidden(true)
    }
}

/// The parts of a widget whose frames a test reads to keep them apart.
enum OnThisDayWidgetPart: Hashable {
    case text
    case mark
    case symbol
    case scrim
}

/// The frames of the text, the calendar mark, the Lock Screen symbol and the scrim under a photo's label, read by the
/// render tests from the layout.
struct OnThisDayWidgetPartFrames: PreferenceKey {
    static var defaultValue: [OnThisDayWidgetPart: Anchor<CGRect>] { [:] }

    static func reduce(
        value: inout [OnThisDayWidgetPart: Anchor<CGRect>], nextValue: () -> [OnThisDayWidgetPart: Anchor<CGRect>]
    ) {
        value.merge(nextValue()) { current, _ in current }
    }
}
