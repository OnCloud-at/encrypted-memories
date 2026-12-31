import CoreGraphics
import GridCore
import Testing
import TimelineCore

@Suite struct GridDivisionGeometryTests {
    private let viewport = CGSize(width: 867, height: 669)

    @Test(arguments: [CGFloat(867), 951])
    func verticalDivisionsUseTheOrdinaryFullWidthAtEveryZoomStep(width: CGFloat) throws {
        let size = CGSize(width: width, height: viewport.height)
        let profile = TimelineGridProfileConfiguration.production.resolver.profile(
            for: TimelineGridViewport(layoutWidth: width))
        #expect(profile.id == "touchRegularTimeline")
        #expect(profile.defaultLevel == 1)
        let engine = SquareTileGridEngine(sectionCounts: [3_000], profile: profile)
        // Literal expected values for the touch-regular ladder: 4, 6, 8, 10, 20 and 30 columns with gaps 4, 3, 2.5,
        // 2, 1 and 1; each tile side is (width - gap x (columns - 1)) / columns. For 867 that yields
        // 213.75, 142, 106.1875, 84.9, 42.4 and 838/30; for 951 it yields 234.75, 156, 116.6875, 93.3, 46.6 and 922/30.
        let expectedColumns = [4, 6, 8, 10, 20, 30]
        let expectedGaps: [CGFloat] = [4, 3, 2.5, 2, 1, 1]
        let expectedSides: [CGFloat] =
            width == 867
            ? [213.75, 142, 106.1875, 84.9, 42.4, 838.0 / 30.0]
            : [234.75, 156, 116.6875, 93.3, 46.6, 922.0 / 30.0]
        for level in 0..<engine.levelCount {
            let plan = engine.framePlan(level: level, viewportSize: size, scrollOffset: .zero, overscan: 0)
            #expect(profile.levels[level].nominalColumns == expectedColumns[level])
            #expect(profile.levels[level].gap == expectedGaps[level])
            let resolved = engine.resolvedMetrics(level: level, width: width)
            #expect(resolved.columns == expectedColumns[level])
            #expect(abs(resolved.slotSide - expectedSides[level]) < 1e-9)
            let row = plan.visibleSlots.filter { $0.row == 0 }.sorted { $0.column < $1.column }
            #expect(row.count == expectedColumns[level])
            let first = try #require(row.first)
            let last = try #require(row.last)
            #expect(first.slotRect.minX == 0)
            #expect(abs(last.slotRect.maxX - width) < 1e-9)
            for pair in zip(row, row.dropFirst()) {
                #expect(abs(pair.1.slotRect.minX - pair.0.slotRect.maxX - expectedGaps[level]) < 1e-9)
            }
            for slot in plan.visibleSlots {
                let point = CGPoint(x: slot.slotRect.midX, y: slot.slotRect.midY)
                #expect(engine.hitTest(contentPoint: point, level: level, width: width)?.index == slot.index)
                #expect(engine.cursorColumn(viewportX: point.x, level: level, width: width) == slot.column)
                #expect(engine.slotRect(flatIndex: slot.index, level: level, width: width) == slot.slotRect)
            }
        }
    }
}
