import CoreGraphics
import GridCore
import Testing
import TimelineCore

/// One level change of the grid, from the first input to the settled level.
@Suite struct GridZoomSessionTests {
    /// A grid as a host shows it: the ladder, the viewport and the outer margin of the normal levels.
    private struct Grid {
        let engine: SquareTileGridEngine
        let size: CGSize
        let margin: CGFloat

        init(
            ladder: String = "regularTimeline", total: Int = 20_000, fillOrder: GridFillOrder = .newestBottomTrailing
        ) throws {
            let profile = try #require(TimelineGridProfileConfiguration.production.profile(id: ladder))
            engine = SquareTileGridEngine(sectionCounts: [total], profile: profile, fillOrder: fillOrder)
            switch ladder {
            case "touchRegularTimeline": (size, margin) = (CGSize(width: 867, height: 669), 0)
            case "touchCompactTimeline": (size, margin) = (CGSize(width: 393, height: 852), 0)
            default: (size, margin) = (CGSize(width: 1_000, height: 700), SquareTileGridEngine.standardOuterMargin)
            }
        }

        var viewport: CGRect { CGRect(origin: .zero, size: size) }
        var centre: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }
        var top: Int { engine.levelCount - 1 }

        func bounds(_ level: Int) -> GridRenderBounds {
            let inset = engine.metrics(level: level).monthLabels ? 0 : margin
            return GridRenderBounds(fullWidth: size.width, leadingInset: inset, trailingInset: inset)
        }

        /// A session that starts at `level`, at `place` of the way through the library.
        func session(
            level: Int, place: CGFloat = 0.5, anchor: CGPoint? = nil, reduceMotion: Bool = false
        ) throws -> GridZoomSession {
            let height = engine.contentSize(level: level, width: bounds(level).layoutWidth).height
            return try #require(
                GridZoomSession(
                    engine: engine, bounds: bounds, viewportHeight: size.height,
                    start: GridZoomState(
                        level: level, placement: .automatic, scrollY: (max(0, height - size.height) * place).rounded()),
                    anchor: anchor ?? centre, preferredMode: .squareFillCrop, reduceMotion: reduceMotion))
        }

        /// The photos of a settled grid that touch the viewport, by index.
        func settled(_ state: GridZoomState) -> [Int: CGRect] {
            let own = bounds(state.level)
            let plan = engine.framePlan(
                level: state.level, viewportSize: own.viewport(height: size.height),
                scrollOffset: CGPoint(x: 0, y: state.scrollY), overscan: 0, columnPhase: state.placement.phase)
            var rects: [Int: CGRect] = [:]
            for slot in plan.visibleSlots where own.translate(slot.viewportRect).intersects(viewport) {
                rects[slot.index] = own.translate(slot.viewportRect)
            }
            return rects
        }
    }

    private static let frame = 1.0 / 60

    private func rects(_ frame: GridZoomFrame) -> [Int: CGRect] {
        // A photo in two places at once is no settled grid: it gets a place that no level has.
        Dictionary(frame.draws.map { ($0.index, $0.rect) }, uniquingKeysWith: { _, _ in .zero })
    }

    private func isClose(_ a: [Int: CGRect], _ b: [Int: CGRect]) -> Bool {
        a.count == b.count
            && a.allSatisfy { index, rect in
                guard let other = b[index] else { return false }
                return abs(rect.minX - other.minX) + abs(rect.minY - other.minY) + abs(rect.width - other.width) < 0.01
            }
    }

    /// Runs the display ticks of a session that moves without input. Returns the level after each tick.
    private func run(_ session: inout GridZoomSession, from time: Double, ticks: Int = 120) -> [Double] {
        var levels: [Double] = []
        for tick in 1...ticks where !session.isSettled {
            _ = session.frame(at: time + Double(tick) * Self.frame)
            levels.append(session.level)
        }
        return levels
    }

    @Test(arguments: ["regularTimeline", "touchRegularTimeline", "touchCompactTimeline"])
    func everyLevelShowsItsSettledGridFromBothNeighbouringPairs(ladder: String) throws {
        let grid = try Grid(ladder: ladder)
        for level in 0...grid.top {
            for direction in [-1, 1] where (0...grid.top).contains(level + direction) {
                var session = try grid.session(level: level)
                let start = session.state(forLevel: level)
                session.scrub(toLevel: Double(level), at: 0)
                session.scrub(toLevel: Double(level) + Double(direction) * 1e-9, at: 1)
                _ = session.frame(at: 1)
                session.scrub(toLevel: Double(level), at: 2)
                #expect(isClose(rects(session.frame(at: 2)), grid.settled(start)), "\(ladder) \(level) at rest")
                session.scrub(toLevel: Double(level + direction), at: 3)
                _ = session.frame(at: 3)
                let arrived = session.frame(at: 4)
                #expect(arrived.draws.allSatisfy { $0.incoming == nil && $0.alpha == 1 })
                #expect(
                    isClose(rects(arrived), grid.settled(session.state(forLevel: level + direction))),
                    "\(ladder) \(level) to \(level + direction)")
            }
        }
    }

    @Test func thePhotoUnderThePointerStays() throws {
        let grid = try Grid()
        let pointer = CGPoint(x: 333, y: 222)
        var session = try grid.session(level: 2, anchor: pointer)
        var height: CGFloat?
        for step in 0...40 {
            session.scrub(toLevel: 2 - Double(step) * 0.05, at: Double(step))
            let frame = session.frame(at: Double(step))
            let held = try #require(
                frame.draws.first {
                    $0.index == session.heldIndex && $0.rect.minY <= pointer.y && pointer.y < $0.rect.maxY
                })
            #expect(held.rect.minX <= pointer.x && pointer.x <= held.rect.maxX + 12, "the pointer stays in its column")
            let fraction = (pointer.y - held.rect.minY) / held.rect.height
            #expect(abs(fraction - (height ?? fraction)) < 1e-6, "the same line of the photo stays under the pointer")
            height = fraction
        }

        // At the first row a denser level reaches the scroll limit before it can centre the photo.
        for ladder in ["regularTimeline", "touchCompactTimeline", "touchRegularTimeline"] {
            let surface = try Grid(ladder: ladder)
            let top: CGFloat = ladder == "regularTimeline" ? 0 : -100
            // The centre of an even number of columns is a gap. Start inside a photo on every surface.
            let point = CGPoint(x: surface.centre.x + 16, y: surface.centre.y)
            let start = GridZoomState(level: 2, placement: .automatic, scrollY: top)
            let photo = try #require(surface.settled(start).first { $0.value.contains(point) }?.key)
            let zoom = try #require(
                GridZoomSession(
                    engine: surface.engine, bounds: surface.bounds, viewportHeight: surface.size.height,
                    minimumScrollY: top, start: start, anchor: point, preferredMode: .squareFillCrop, reduceMotion: true
                ))
            #expect(zoom.heldIndex == photo)
            #expect(zoom.state(forLevel: 3).scrollY == top)
            let larger = zoom.state(forLevel: 1)
            #expect(surface.settled(larger)[photo]?.contains(point) == true, "\(ladder)")
        }
    }

    @Test func theRowOfTheHeldPhotoKeepsItsPhotosAndEveryRowIsComplete() throws {
        let grid = try Grid()
        var session = try grid.session(level: 1)
        session.step(to: 2, at: 0)
        for tick in 1...40 {
            let frame = session.frame(at: Double(tick) * Self.frame)
            guard !frame.isSettled else { break }
            let held = try #require(frame.draws.first { $0.index == session.heldIndex })
            #expect(frame.draws.allSatisfy { $0.alpha == 1 }, "no photo fades against the background")
            for row in Dictionary(grouping: frame.draws, by: { ($0.rect.minY * 100).rounded() }).values {
                let ordered = row.sorted { $0.rect.minX < $1.rect.minX }
                let pitch = ordered[1].rect.minX - ordered[0].rect.minX
                #expect(ordered[0].rect.minX <= grid.margin + 0.01 && ordered.last!.rect.maxX >= grid.size.width - 24)
                let pitches = zip(ordered, ordered.dropFirst()).map { $1.rect.minX - $0.rect.minX }
                #expect(pitches.allSatisfy { abs($0 - pitch) < 0.01 })
                guard abs(ordered[0].rect.minY - held.rect.minY) < 0.01 else { continue }
                #expect(ordered.allSatisfy { $0.incoming == nil })
                #expect(ordered.map(\.index) == Array(ordered[0].index..<(ordered[0].index + ordered.count)))
            }
        }
    }

    @Test func theExchangeFollowsTheSizeEvenAtTheEdges() throws {
        let grid = try Grid(ladder: "touchCompactTimeline")
        var pinch = try grid.session(level: 1)
        pinch.scrub(toLevel: 1, at: 0)
        pinch.scrub(toLevel: 1.51, at: Self.frame)
        let first = pinch.frame(at: Self.frame)
        let held = try #require(first.draws.first { $0.rect.contains(grid.centre) })
        let rows = Dictionary(grouping: first.draws, by: { ($0.rect.midY * 100).rounded() })
        var shares = Set<Double>()
        for row in rows.values where row[0].rect.midY > held.rect.maxY {
            let share = row[0].exchange
            #expect(share > 0 && share < 1)
            #expect(row.allSatisfy { $0.incoming != nil && $0.exchange == share })
            #expect(row.count == 5, "the entering strips change with the three inner columns")
            shares.insert(share)
        }
        #expect(shares.count > 1, "adjacent rows overlap without switching together")
        #expect(!pinch.isAnimating)
        #expect(pinch.frame(at: 1).draws == first.draws, "a held pinch stays still")
        pinch.scrub(toLevel: 1.85, at: 2)
        #expect(pinch.frame(at: 2).draws.allSatisfy { $0.incoming == nil })
        pinch.scrub(toLevel: 1.51, at: 3)
        #expect(pinch.frame(at: 3).draws == first.draws, "returning to the same size restores the same blend")
    }

    @Test func aNewPinchFindsTheHeldPhotoEvenWhenItsIndexRepeats() throws {
        let grid = try Grid(ladder: "touchCompactTimeline")
        let point = CGPoint(x: 45, y: 480)
        var pinch = try grid.session(level: 1, anchor: point)
        pinch.scrub(toLevel: 1, at: 0)
        pinch.scrub(toLevel: 1.28, at: 0.6)
        let copies = pinch.frame(at: 0.61).draws.filter { $0.index == pinch.heldIndex }
        let edge = try #require(copies.first { !$0.rect.contains(point) })
        #expect(copies.contains { $0.rect.contains(point) })
        #expect(!edge.rect.contains(point))

        let target = pinch.release(at: 0.62)
        let settled = pinch.state(forLevel: target)
        let other = try #require(
            grid.settled(settled).first { $0.key != pinch.heldIndex && grid.viewport.contains($0.value) })
        let touch = CGPoint(x: other.value.midX, y: other.value.midY)
        let next = try #require(
            GridZoomSession(
                engine: grid.engine, bounds: grid.bounds, viewportHeight: grid.size.height,
                start: settled, anchor: touch, preferredMode: .squareFillCrop, reduceMotion: false))
        #expect(next.heldIndex == other.key)
    }

    @Test func aSlotWithoutAPartnerFadesWithTheExchange() throws {
        // A library that ends inside the viewport: the last photos of five columns have no place in seven columns.
        let grid = try Grid(total: 33, fillOrder: .topLeading)
        var session = try grid.session(level: 1, place: 0)
        session.step(to: 2, at: 0)
        var fading: [Double] = []
        var counts: [Int] = []
        for tick in 1...60 {
            let frame = session.frame(at: Double(tick) * Self.frame)
            guard !frame.isSettled else { break }
            fading += frame.draws.filter { $0.alpha < 1 }.map(\.alpha)
            counts.append(frame.draws.count)
        }
        #expect(!fading.isEmpty && fading == fading.sorted(by: >), "they fade out, never back")
        #expect(counts.last! < counts.max()!, "and are gone after the exchange")
    }

    @Test(arguments: [false, true])
    func aStepSettlesAtItsTarget(whileMoving: Bool) throws {
        let grid = try Grid()
        var session = try grid.session(level: whileMoving ? 1 : 2)
        if whileMoving {
            session.step(to: 2, at: 0)
            var levels = run(&session, from: 0, ticks: 9)
            let time = 9 * Self.frame
            let before = session.level
            session.step(to: 3, at: time)
            #expect(session.level == before, "the picture does not move at the command")
            levels += run(&session, from: time)
            let speeds = zip(levels, levels.dropFirst()).map { $1 - $0 }
            #expect(speeds[8] > speeds[7] && speeds[8] < speeds[7] * 2, "the speed goes on and grows with the way")
        } else {
            session.step(to: 3, at: 0)
            let levels = run(&session, from: 0)
            #expect(levels[0] > 2.01, "the motion starts in the first frame")
            #expect(zip(levels, levels.dropFirst()).allSatisfy { $0 <= $1 }, "no way back, no overshoot")
        }
        #expect(session.isSettled && session.level == 3)
        #expect(session.frame(at: 10).draws.isEmpty, "the host draws the settled grid from here")
    }

    @Test func aReleaseSettlesOnThePhotosOnScreen() throws {
        let grid = try Grid()
        func released(at level: Double, steps: Int, stepTime: Double) throws -> Int {
            var session = try grid.session(level: 2)
            session.scrub(toLevel: 2, at: 0)
            for step in 1...steps {
                let time = Double(step) * stepTime
                session.scrub(toLevel: 2 + (level - 2) * Double(step) / Double(steps), at: time)
                _ = session.frame(at: time)
            }
            return session.release(at: Double(steps) * stepTime + 1)
        }
        #expect(try released(at: 2.45, steps: 10, stepTime: 1) == 2, "below the lower threshold the grid returns")
        #expect(try released(at: 2.56, steps: 10, stepTime: 1) == 3, "above the upper threshold the grid advances")
        #expect(try released(at: 2.01, steps: 1, stepTime: 1) == 3, "a short pinch still moves one level")
        #expect(try released(at: 1.99, steps: 1, stepTime: 1) == 1)

        // A release between the two thresholds keeps the last whole size, even before the next display tick.
        for reduced in [false, true] {
            for (turn, stop, target) in [(1.8, 1.48, 2), (1.2, 1.52, 1)] {
                var pinch = try grid.session(level: 1, reduceMotion: reduced)
                pinch.scrub(toLevel: 1, at: 0)
                pinch.scrub(toLevel: turn, at: 1)
                pinch.scrub(toLevel: stop, at: 2)
                #expect(pinch.release(at: 3) == target)
                #expect(pinch.isSettled == reduced)
            }
        }

        // UIKit supplies one more sample on lift, even after the fingers have stopped.
        var heldPinch = try grid.session(level: 2)
        heldPinch.scrub(toLevel: 2, at: 0)
        heldPinch.scrub(toLevel: 2.4, at: 0.02)
        heldPinch.scrub(toLevel: 2.4, at: 0.2)
        #expect(heldPinch.release(at: 0.2) == 2)

        // A flick carries a partly completed step through to the next level.
        var flick = try grid.session(level: 2)
        flick.scrub(toLevel: 2, at: 0)
        for step in 1...4 {
            flick.scrub(toLevel: 2 + Double(step) * 0.1, at: Double(step) / 90)
            _ = flick.frame(at: Double(step) / 90)
        }
        #expect(flick.release(at: 4.0 / 90) == 3)
        let levels = run(&flick, from: 4.0 / 90)
        #expect(levels[0] - 2.4 > 0.05, "the motion goes on with the speed of the fingers")
        #expect(flick.isSettled && flick.level == 3)

        // At the target a moving pinch can still travel a little, even if a frame arrives at release.
        for direction in [-1, 1] {
            var fast = try grid.session(level: 2)
            let target = 2 + direction
            // A 40 ms step reaches the target fast enough to exercise both travel limits.
            let releaseTime = 0.02
            fast.scrub(toLevel: 2, at: -releaseTime)
            fast.scrub(toLevel: Double(target), at: releaseTime)
            #expect(fast.release(at: releaseTime) == target)
            #expect(!fast.frame(at: releaseTime).isSettled)
            let travel = run(&fast, from: releaseTime).map { ($0 - Double(target)) * Double(direction) }
            let peak = try #require(travel.max())
            #expect(peak > 0 && peak <= (direction < 0 ? 0.021 : 0.161))
            #expect(fast.isSettled && fast.level == Double(target))
        }
    }

    @Test func aNewPinchCanCatchTheSpringAtEitherEnd() throws {
        let grid = try Grid(ladder: "touchCompactTimeline")
        for (start, raw) in [(1, -1.0), (grid.top - 1, Double(grid.top + 1))] {
            for cancelled in [false, true] {
                var session = try grid.session(level: start)
                session.scrub(toLevel: Double(start), at: 0)
                session.scrub(toLevel: raw, at: Self.frame)
                let target = session.release(at: Self.frame, cancelled: cancelled)
                #expect(target == (cancelled ? start : (raw < 0 ? 0 : grid.top)))
                let time = Self.frame + 0.05
                _ = session.frame(at: time)
                let caught = session.level
                #expect(session.scrubOrigin <= Double(grid.top), "a new pinch starts without hidden over-travel")
                #expect(caught > -Double(GridLiveZoomBounds.maxOverZoom) && caught <= Double(grid.top))
                session.scrub(toLevel: session.scrubOrigin, at: time)
                #expect(abs(session.level - caught) < 1e-9)
                session.release(at: time, cancelled: true)
                _ = run(&session, from: time)
                #expect(session.isSettled && session.level == Double(target))
            }
        }
    }

    @Test func theLastPhotoCanBeHeldEvenWhenItIsAlone() throws {
        for count in [1, 100_000] {
            let grid = try Grid(ladder: "touchCompactTimeline", total: count)
            let rect = try #require(
                grid.engine.slotRect(
                    flatIndex: count - 1, level: grid.top, width: grid.size.width, columnPhase: nil))
            let height = grid.engine.contentSize(level: grid.top, width: grid.size.width).height
            let point = CGPoint(x: rect.midX, y: rect.midY - max(0, height - grid.size.height).rounded())
            var session = try grid.session(level: grid.top, place: 1, anchor: point)
            #expect(session.heldIndex == count - 1)
            session.step(to: grid.top - 1, at: 0)
            let frame = session.frame(at: Self.frame)
            #expect(frame.draws.contains { $0.index == count - 1 && $0.incoming == nil })
        }
    }

    @Test func onePinchRunsThroughEveryLevel() throws {
        for scale in [CGFloat.zero, -1, .infinity, .nan] {
            #expect(GridPinchDensityPolicy.continuousLevelDelta(pinchScale: scale) == 0)
        }
        for ladder in ["touchCompactTimeline", "touchRegularTimeline"] {
            let touch = try Grid(ladder: ladder)
            for (start, scale) in [(0, CGFloat(1) / 32), (touch.top, 32)] {
                var pinch = try touch.session(level: start)
                pinch.scrub(toLevel: Double(start), at: 0)
                let delta = GridPinchDensityPolicy.continuousLevelDelta(pinchScale: scale)
                pinch.scrub(toLevel: pinch.scrubOrigin - Double(delta), at: 1)
                #expect(pinch.release(at: 2) == touch.top - start)
            }
        }
        let grid = try Grid()
        var session = try grid.session(level: 0)
        session.scrub(toLevel: 0, at: 0)
        for step in 1...(grid.top * 50) {
            session.scrub(toLevel: Double(step) / 50, at: Double(step) * Self.frame)
            let frame = session.frame(at: Double(step) * Self.frame)
            #expect(!frame.isSettled && !frame.draws.isEmpty)
        }
        let end = Double(grid.top * 50) * Self.frame + 1
        #expect(session.release(at: end) == grid.top)
        _ = run(&session, from: end)
        #expect(session.isSettled && session.level == Double(grid.top))
    }

    @Test func pastTheLargestPhotosTheGridGivesWayAndReturns() throws {
        let grid = try Grid()
        let anchor = CGPoint(x: grid.centre.x + 45, y: grid.centre.y - 27)
        var session = try grid.session(level: 0, anchor: anchor)
        session.scrub(toLevel: 0, at: 0)
        let atRest = try #require(session.frame(at: 0).draws.first { $0.index == session.heldIndex }).rect
        let original = session
        session.scrub(toLevel: 0.8, at: 0.1)
        _ = session.frame(at: 0.4)
        session.scrub(toLevel: -3, at: 1)
        var direct = original
        direct.scrub(toLevel: -3, at: 1)
        #expect(isClose(rects(session.frame(at: 1.3)), rects(direct.frame(at: 1.3))))
        #expect(session.level < 0 && session.level >= -Double(GridLiveZoomBounds.maxOverZoom))
        let pulled = try #require(session.frame(at: 1.3).draws.first { $0.index == session.heldIndex }).rect
        #expect(pulled.width > atRest.width)
        #expect(abs((anchor.x - pulled.minX) / pulled.width - (anchor.x - atRest.minX) / atRest.width) < 0.001)
        #expect(abs((anchor.y - pulled.minY) / pulled.height - (anchor.y - atRest.minY) / atRest.height) < 0.001)
        let again = GridLiveZoomBounds.visualLevel(
            rawLevel: CGFloat(session.scrubOrigin), levelCount: grid.engine.levelCount)
        #expect(abs(Double(again) - session.level) < 1e-9, "a new pinch continues from the same picture")
        #expect(session.release(at: 2) == 0)
        _ = run(&session, from: 2)
        #expect(session.isSettled && session.level == 0)
    }

    @Test func aFrameDrawsOnlyWhatTouchesTheViewport() throws {
        let grid = try Grid()
        for lower in 0..<grid.top {
            var session = try grid.session(level: lower)
            let target = grid.settled(session.state(forLevel: lower + 1))
            let denser = target.count
            let needed = Set(target.keys).union(grid.settled(session.state(forLevel: lower)).keys)
            session.scrub(toLevel: Double(lower), at: 0)
            for step in 1...20 {
                session.scrub(toLevel: Double(lower) + Double(step) / 20, at: Double(step) * Self.frame)
                let frame = session.frame(at: Double(step) * Self.frame)
                #expect(Set(frame.warm) == (step == 1 ? needed : []))
                #expect(frame.draws.allSatisfy { $0.rect.intersects(grid.viewport) })
                #expect(frame.draws.count <= denser, "never more slots than the denser level shows")
            }
        }
    }

    @Test func aLevelThatLeavesItsPairTakesTheExchangeWithIt() throws {
        let grid = try Grid()
        var session = try grid.session(level: 1)
        session.step(to: 3, at: 0)
        var shares: [Double] = [0]
        for tick in 1...90 {
            let frame = session.frame(at: Double(tick) * Self.frame)
            guard !frame.isSettled, session.level < 2 else { break }
            // Without a slot in exchange the grid shows the photos of one level: the lower one before, the upper after.
            shares.append(frame.draws.first { $0.incoming != nil }?.exchange ?? (shares.last! > 0 ? 1 : 0))
        }
        #expect(shares.last == 1, "the exchange has ended when the level passes the next one")
        let steps = zip(shares, shares.dropFirst()).map { $1 - $0 }
        #expect(steps.filter { $0 > 0 }.count >= 2, "and it is still a fade, not a cut")
    }

    @Test func reduceMotionShowsWholeLevelsOnly() throws {
        let grid = try Grid()
        var step = try grid.session(level: 2, reduceMotion: true)
        step.step(to: 3, at: 0)
        #expect(step.isSettled && step.level == 3)

        var pinch = try grid.session(level: 2, reduceMotion: true)
        pinch.scrub(toLevel: 2, at: 0)
        #expect(isClose(rects(pinch.frame(at: 0)), grid.settled(pinch.state(forLevel: 2))))
        pinch.scrub(toLevel: 2.4, at: 1)
        #expect(isClose(rects(pinch.frame(at: 1)), grid.settled(pinch.state(forLevel: 2))))
        pinch.scrub(toLevel: 2.6, at: 2)
        let turned = pinch.frame(at: 2)
        #expect(turned.draws.allSatisfy { $0.incoming == nil })
        #expect(isClose(rects(turned), grid.settled(pinch.state(forLevel: 3))))
        pinch.scrub(toLevel: 2.48, at: 3)
        #expect(pinch.frame(at: 3).draws == turned.draws)
        #expect(pinch.release(at: 4) == 3 && pinch.isSettled)
    }

    @Test func anEmptyOrSectionedGridHasNoSession() throws {
        let profile = try #require(TimelineGridProfileConfiguration.production.profile(id: "regularTimeline"))
        for counts in [[], [0], [40, 40]] {
            let engine = SquareTileGridEngine(sectionCounts: counts, profile: profile)
            #expect(
                GridZoomSession(
                    engine: engine, bounds: { _ in GridRenderBounds(fullWidth: 1_000) }, viewportHeight: 700,
                    start: GridZoomState(level: 2, placement: .automatic, scrollY: 0), anchor: CGPoint(x: 500, y: 350),
                    preferredMode: .squareFillCrop, reduceMotion: false) == nil)
        }
    }
}
