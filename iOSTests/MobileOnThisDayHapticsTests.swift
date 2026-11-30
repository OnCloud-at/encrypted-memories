import MemoriesFeature
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile

/// The iOS adapter plays exactly one system feedback per On This Day haptic event.
final class MobileOnThisDayHapticsTests: XCTestCase {
    @MainActor func testEachEventPlaysExactlyOneFeedback() {
        var played: [UIImpactFeedbackGenerator.FeedbackStyle] = []
        let haptics = MobileOnThisDayHaptics { played.append($0) }

        haptics.play(.cardChanged)
        XCTAssertEqual(played, [.light])
        haptics.play(.reachedStackEnd)
        XCTAssertEqual(played, [.light, .soft])
        haptics.play(.yearsScrolledToStack)
        XCTAssertEqual(played, [.light, .soft, .soft])
    }
}
