import MemoriesFeature
import UIKit

/// Plays the system feedback for an On This Day haptic event. When an event fires is the shared rule of
/// `OnThisDayHaptic`; this adapter only chooses the feedback: a light impact for a new photo, a softer one for the end
/// of a stack and for a flick that lands on another year. The system's haptics setting decides whether anything is
/// felt.
@MainActor
final class MobileOnThisDayHaptics {
    /// Plays one impact; tests replace it.
    typealias Player = @MainActor (UIImpactFeedbackGenerator.FeedbackStyle) -> Void

    private let player: Player

    init(player: @escaping Player = MobileOnThisDayHaptics.systemImpact) {
        self.player = player
    }

    func play(_ event: OnThisDayHaptic) {
        player(Self.style(for: event))
    }

    static func style(for event: OnThisDayHaptic) -> UIImpactFeedbackGenerator.FeedbackStyle {
        switch event {
        case .cardChanged: .light
        case .reachedStackEnd, .yearsScrolledToStack: .soft
        }
    }

    private static func systemImpact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}
