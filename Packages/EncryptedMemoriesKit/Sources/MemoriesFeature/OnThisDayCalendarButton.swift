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
    private let action: () -> Void
    @State private var bounces = 0

    /// - Parameter isVisible: false while the host keeps the button in its bar but hides it, for example under the
    ///   launch cover. The once-per-day bounce waits until the button shows.
    public init(model: OnThisDayModel?, isVisible: Bool = true, action: @escaping () -> Void) {
        self.model = model
        self.isVisible = isVisible
        self.action = action
    }

    public var body: some View {
        let hasUnseen = model?.hasUnseenMemories == true
        Button(action: action) {
            Label(OnThisDayText.title, systemImage: hasUnseen ? "calendar.badge" : "calendar")
                .symbolEffect(.bounce, options: .nonRepeating, value: bounces)
        }
        .disabled(model == nil || model?.content == .unavailable)
        .help(OnThisDayText.title)
        .accessibilityValue(hasUnseen ? OnThisDayText.newMemories : "")
        .accessibilityAddTraits(model?.isExpanded == true ? .isSelected : [])
        .task(id: hasUnseen && isVisible) {
            guard isVisible, OnThisDayMotion.attentionBounceIsEnabled, !reduceMotion,
                model?.consumeAttentionBounce() == true
            else { return }
            bounces += 1
        }
    }
}
