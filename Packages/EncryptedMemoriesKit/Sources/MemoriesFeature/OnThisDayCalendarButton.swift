import SwiftUI
import TimelineCore

/// The calendar control that opens and closes the On This Day area. Each platform places it in its native toolbar
/// from the first frame on; without a model yet, for example while the account opens, it stays disabled.
///
/// It shows `calendar.badge` while today has memories that this account has not opened yet, and the plain calendar
/// otherwise. Once per day it bounces when such memories appear; Reduce Motion and `OnThisDayMotion` can turn that off.
public struct OnThisDayCalendarButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let model: OnThisDayModel?
    private let isVisible: Bool
    private let isAreaShown: Bool
    private let action: () -> Void
    @State private var bounces = 0

    /// - Parameters:
    ///   - isVisible: false while the person cannot see the button, for example under the launch cover or in a
    ///     window in the background. The once-per-day bounce waits until the button shows.
    ///   - isAreaShown: the host shows the area now; the control is on exactly then.
    public init(model: OnThisDayModel?, isVisible: Bool, isAreaShown: Bool, action: @escaping () -> Void) {
        self.model = model
        self.isVisible = isVisible
        self.isAreaShown = isAreaShown
        self.action = action
    }

    public var body: some View {
        let hasUnseen = model?.hasUnseenMemories == true
        // A toggle in button style: the bar shows and announces "on" exactly while the area shows. A selected trait on
        // a plain bar button does not reach VoiceOver.
        Toggle(isOn: Binding(get: { isAreaShown }, set: { _ in action() })) {
            Label(OnThisDayText.title, systemImage: hasUnseen ? "calendar.badge" : "calendar")
                .symbolEffect(.bounce, options: .nonRepeating, value: bounces)
        }
        .toggleStyle(.button)
        .disabled(model == nil || model?.content == .unavailable)
        .help(OnThisDayText.title)
        .accessibilityValue(hasUnseen ? OnThisDayText.newMemories : "")
        .task(id: BounceTrigger(hasUnseen: hasUnseen, isVisible: isVisible, dayID: model?.dayID)) {
            guard isVisible, OnThisDayMotion.attentionBounceIsEnabled, !reduceMotion,
                model?.consumeAttentionBounce() == true
            else { return }
            bounces += 1
        }
    }
}

/// A new day with unseen memories asks for the bounce again, also while the app stays open across midnight.
private struct BounceTrigger: Equatable {
    let hasUnseen: Bool
    let isVisible: Bool
    let dayID: String?
}
