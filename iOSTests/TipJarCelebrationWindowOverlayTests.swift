import Testing
import UIKit

@testable import DesignSystemUIKitAdapter

@Suite("Tip jar celebration UIKit window overlay")
@MainActor
struct TipJarCelebrationWindowOverlayTests {
    @Test("The native foreground window never becomes key and forwards every touch")
    func windowRemainsNonKeyAndPassesThroughTouches() throws {
        let scene = try #require(
            UIApplication.shared.foregroundWindowScene
        )
        let window = TipJarCelebrationPassthroughWindow(windowScene: scene)

        #expect(!window.canBecomeKey)
        #expect(window.hitTest(.zero, with: nil) == nil)
    }
}
