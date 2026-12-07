import CoreGraphics
import Foundation
import GridCore
import Testing

@testable import TimelineFeature

/// Pure, headless tests for the canonical `SquareTileGridEngine` (no Metal, no window). These pin the
/// engine's geometry contract before any thumbnail/renderer wiring: square slots, first-class gaps,
/// width-filling columns (no black left/right), hit testing on the square slot, engine-owned zoom metrics,
/// and anchor preservation.
@Suite struct SquareTileGridEngineTests {
    // A single large section so rows pack cleanly (the production layout anchors bottom-right; a single
    // section keeps the math obvious while still exercising the real kernel).
    private func engine(_ count: Int = 2000) -> SquareTileGridEngine {
        SquareTileGridEngine.testRegular(sectionCounts: [count])
    }
    private let width: CGFloat = 1400

    // globalIndex ⇄ (section, row, column) round-trips at a settled level.
    @Test func rowColumnRoundTrips() {
        let e = engine()
        for flat in [0, 1, 50, 137, 999, 1999] {
            guard let loc = e.locate(flatIndex: flat, level: 2, width: width) else {
                Issue.record("no loc for \(flat)")
                continue
            }
            #expect(e.flatIndex(section: loc.section, row: loc.row, column: loc.column, level: 2, width: width) == flat)
        }
    }
}
