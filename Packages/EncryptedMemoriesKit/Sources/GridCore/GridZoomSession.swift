import CoreGraphics

// MARK: - GridZoomSession
//
// One change of the grid level, from the first input to the settled level. The level is one number with
// fractions between two levels. A finger, a trackpad, a button, a key and a menu command all move this number.
//
// Between two neighbouring levels every slot has a place relative to the held photo and moves in a straight
// line. The row of the held photo keeps its photos. Every other slot shows the photo of one level or of the
// other. The share of the two photos follows the size of the grid, so the exchange moves with the hand and
// with the spring, and turns back with them. It has no clock of its own.
//
// The session is a value. Time is passed in. A host creates it at the first input, passes the input on, draws
// one frame per display tick and applies the state of the target level to its scroll view.

/// A press cannot use a new layout before its first successful frame. A blocked press also wakes a renderer
/// that exhausted its retries. The press itself is never replayed.
package struct GridZoomActionGate {
    package var isBlocked = false

    package init() {}

    package func blocksPress(requestFrame: () -> Void) -> Bool {
        if isBlocked { requestFrame() }
        return isBlocked
    }
}

/// Named limits of a level change.
package struct GridZoomTuning: Equatable, Sendable {
    /// Response of the critically damped spring that carries a step or a release to its level, in seconds.
    package var springResponse = 0.50
    /// Positions between two levels, counted from the level with the larger tiles, between which the slots
    /// change their photos.
    package var exchangeStart = 0.16
    package var exchangeEnd = 0.76
    /// Spread the exchange over the rows. The farthest rows start first when the grid contracts.
    package var rowSpread = 0.24
    /// Position between two levels at which a release takes the other level.
    package var releaseAt = 0.5
    /// Distance on either side of `releaseAt` where a release keeps the last whole level.
    /// Reduce Motion uses the same thresholds to switch levels during a pinch.
    package var releaseHysteresis = 0.03
    /// Avoid pulling a larger column across the anchor on a fast spread.
    package var maximumExpansionRunout = 0.02
    /// Distance from the start below which a gesture has no direction yet.
    package var directionDeadBand = 0.02
    /// Time of finger travel that is added to the level at a release.
    package var releaseProjection = 0.08
    /// Weight of a new sample in the estimate of the finger speed.
    package var velocitySmoothing = 0.25
    /// Distance and speed below which the spring rests on its level.
    package var settleDistance = 0.002
    package var settleSpeed = 0.05
    /// Rows beyond the viewport that take part, as a fraction of the viewport height.
    package var overscan: CGFloat = 0.15

    package static let `default` = GridZoomTuning()
}

/// Level, column phase and scroll offset of a settled grid.
package struct GridZoomState: Equatable, Sendable {
    package var level: Int
    package var columnPhase: Int?
    package var scrollY: CGFloat

    package init(level: Int, columnPhase: Int?, scrollY: CGFloat) {
        self.level = level
        self.columnPhase = columnPhase
        self.scrollY = scrollY
    }
}

/// One slot of a zoom frame in render space.
package struct GridZoomDraw: Equatable, Sendable {
    package let index: Int
    package let rect: CGRect
    package let alpha: Double
    /// The photo that takes the slot over. Nil outside an exchange.
    package let incoming: Int?
    /// Share of `incoming`, 0...1.
    package let exchange: Double

    package init(index: Int, rect: CGRect, alpha: Double = 1, incoming: Int? = nil, exchange: Double = 0) {
        self.index = index
        self.rect = rect
        self.alpha = alpha
        self.incoming = incoming
        self.exchange = exchange
    }
}

package struct GridZoomFrame: Equatable, Sendable {
    /// The slots that touch the viewport. Empty when the session has settled.
    package let draws: [GridZoomDraw]
    /// How a photo fits its slot: the modes of the two levels and the position between them.
    package let content: TileContentDisplayTransition
    /// The photos of a pair of levels, once, in the frame that enters the pair.
    package let warm: [Int]
    package let isSettled: Bool

    package init(
        draws: [GridZoomDraw], content: TileContentDisplayTransition, warm: [Int] = [], isSettled: Bool = false
    ) {
        self.draws = draws
        self.content = content
        self.warm = warm
        self.isSettled = isSettled
    }
}

package struct GridZoomSession: Sendable {
    package let tuning: GridZoomTuning
    private let engine: SquareTileGridEngine
    private let bounds: [GridRenderBounds]
    private let viewport: CGRect
    private let minimumScrollY: CGFloat
    private let bottomInset: CGFloat
    private let preferredMode: TileContentDisplayMode
    private let reduceMotion: Bool
    private let start: GridZoomState
    /// The photo that keeps its place.
    package let heldIndex: Int
    private let anchorFraction: CGPoint
    private let anchorPoint: CGPoint

    /// The level on screen. Below zero while a pinch pulls past the largest tiles.
    package var level: Double {
        Double(GridLiveZoomBounds.visualLevel(rawLevel: CGFloat(scrubOrigin), levelCount: engine.levelCount))
    }
    /// Keep the spring in gesture coordinates. The elastic projection has no inverse at its limit.
    package private(set) var scrubOrigin: Double
    /// The level that the session settles on. Nil while a finger decides.
    package private(set) var targetLevel: Int?
    package private(set) var isSettled = false
    private var velocity = 0.0
    private var lastTime: Double?

    private var fingerDown = false
    private var gestureStartLevel: Int
    private var gestureStartPosition: Double
    private var directionResolved = false
    private var lastScrubTime = 0.0
    /// The last whole level beyond the release thresholds, also the display level for Reduce Motion.
    private var shownLevel: Int

    private var pair: Pair?

    /// - Parameters:
    ///   - bounds: the render bounds of each level.
    ///   - minimumScrollY: the offset of the first row, negative under a navigation bar.
    ///   - bottomInset: the distance that the scroll view can scroll past the end of the content.
    ///   - anchor: the point in render space that holds its photo: the pointer, the fingers or the centre.
    package init?(
        engine: SquareTileGridEngine, bounds: (Int) -> GridRenderBounds, viewportHeight: CGFloat,
        minimumScrollY: CGFloat = 0, bottomInset: CGFloat = 0,
        start: GridZoomState, anchor: CGPoint, preferredMode: TileContentDisplayMode, reduceMotion: Bool,
        tuning: GridZoomTuning = .default
    ) {
        guard engine.levelCount > 1, engine.sectionCounts.count == 1 else { return nil }
        let all = (0..<engine.levelCount).map(bounds)
        let own = all[engine.clampLevel(start.level)]
        guard
            let item = engine.anchorItem(
                nearContentPoint: CGPoint(x: anchor.x - own.leadingInset, y: anchor.y + start.scrollY),
                level: start.level, width: own.layoutWidth, columnPhase: start.columnPhase)
        else { return nil }
        self.engine = engine
        self.bounds = all
        self.tuning = tuning
        self.start = start
        self.preferredMode = preferredMode
        self.reduceMotion = reduceMotion
        self.minimumScrollY = minimumScrollY
        self.bottomInset = bottomInset
        viewport = CGRect(x: 0, y: 0, width: own.fullWidth, height: viewportHeight)
        heldIndex = item.flatIndex
        anchorFraction = item.localFraction
        anchorPoint = anchor
        scrubOrigin = Double(start.level)
        gestureStartLevel = start.level
        gestureStartPosition = Double(start.level)
        shownLevel = start.level
    }

    /// True while the picture changes without input.
    package var isAnimating: Bool { !isSettled && !fingerDown }

    /// A physical gesture may continue the motion only over the same photo.
    package func holdsPhoto(at point: CGPoint) -> Bool {
        guard let pair else {
            let own = bounds[engine.clampLevel(start.level)]
            return engine.hitTest(
                contentPoint: CGPoint(x: point.x - own.leadingInset, y: point.y + start.scrollY),
                level: start.level, width: own.layoutWidth, columnPhase: start.columnPhase)?.index == heldIndex
        }
        let shown = reduceMotion ? Double(shownLevel) : level
        let progress = CGFloat(shown - Double(pair.lower))
        let scale = overstretchScale(of: pair, progress: progress)
        return frameRect(from: pair.fromAnchor, to: pair.toAnchor, progress: progress, overstretchScale: scale)
            .contains(point)
    }

    /// The settled grid of a level in this session: the held photo stays under the anchor point.
    package func state(forLevel lv: Int) -> GridZoomState {
        if lv == start.level { return start }
        let own = bounds[lv]
        let width = own.layoutWidth
        let point = CGPoint(x: anchorPoint.x - own.leadingInset, y: anchorPoint.y)
        let column = engine.cursorColumn(viewportX: point.x, level: lv, width: width)
        let phase = engine.columnPhase(forItem: heldIndex, targetColumn: column, level: lv, width: width)
        let y = engine.anchoredScrollOffset(
            flatIndex: heldIndex, localFraction: anchorFraction, viewportPoint: point, level: lv, width: width,
            columnPhase: phase
        ).y
        return GridZoomState(
            level: lv, columnPhase: phase,
            scrollY: engine.clampScrollOffsetY(
                y, level: lv, width: width, viewportHeight: viewport.height - bottomInset, columnPhase: phase,
                minimumScrollY: minimumScrollY))
    }

    // MARK: Input

    /// A finger or a trackpad moves the level. `raw` may lie outside the ladder.
    package mutating func scrub(toLevel raw: Double, at time: Double) {
        advanceSpring(to: time)
        guard raw.isFinite else { return }
        let top = engine.levelCount - 1
        let bounded = min(raw, Double(top))
        if !fingerDown {
            fingerDown = true
            isSettled = false
            gestureStartLevel = targetLevel ?? start.level
            gestureStartPosition = bounded
            directionResolved = false
            targetLevel = nil
            velocity = 0
        } else if time > lastScrubTime {
            let elapsed = time - lastScrubTime
            if elapsed > tuning.releaseProjection {
                velocity = 0
            } else {
                let sample = (bounded - scrubOrigin) / elapsed
                let limit = Double(top) / tuning.releaseProjection
                velocity += tuning.velocitySmoothing * (sample - velocity)
                velocity = min(limit, max(-limit, velocity))
            }
        }
        lastScrubTime = time
        scrubOrigin = bounded
        if abs(scrubOrigin - gestureStartPosition) >= tuning.directionDeadBand { directionResolved = true }
        while shownLevel < top, level >= Double(shownLevel) + tuning.releaseAt + tuning.releaseHysteresis {
            shownLevel += 1
        }
        while shownLevel > 0, level <= Double(shownLevel) - 1 + tuning.releaseAt - tuning.releaseHysteresis {
            shownLevel -= 1
        }
    }

    /// The finger lifts. Returns the level that the session settles on.
    @discardableResult
    package mutating func release(at time: Double, cancelled: Bool = false) -> Int {
        guard fingerDown else { return targetLevel ?? gestureStartLevel }
        fingerDown = false
        lastTime = time
        if time - lastScrubTime > tuning.releaseProjection { velocity = 0 }
        let moved = scrubOrigin - gestureStartPosition
        let target: Double
        if cancelled {
            target = Double(gestureStartLevel)
        } else if !directionResolved {
            // A pinch too short to leave the dead band still moves one level in its direction.
            target = Double(gestureStartLevel) + (abs(moved) > 1e-6 ? (moved < 0 ? -1 : 1) : 0)
        } else {
            // Preserve the last whole level inside the release dead band.
            let projected = max(0, scrubOrigin + velocity * tuning.releaseProjection)
            let lower = projected.rounded(.down)
            let distance = projected - lower - tuning.releaseAt
            if abs(distance) < tuning.releaseHysteresis {
                target = min(lower + 1, max(lower, Double(shownLevel)))
            } else {
                target = lower + (distance >= 0 ? 1 : 0)
            }
        }
        let settled = engine.clampLevel(Int(target))
        targetLevel = settled
        if !reduceMotion, !cancelled {
            // The excess speed contributes v * t * exp(-omega * t), peaking at t = 1 / omega.
            // Keep the release before the next exchange. Larger tiles need less travel.
            let distance = Double(settled) - scrubOrigin
            let limit = angularFrequency * exp(1.0)
            if distance <= 0 {
                velocity = max(velocity, angularFrequency * distance - limit * tuning.maximumExpansionRunout)
            }
            if distance >= 0 {
                velocity = min(velocity, angularFrequency * distance + limit * tuning.exchangeStart)
            }
        }
        if reduceMotion { settle(on: settled) }
        return settled
    }

    /// A button, a key or a menu command. During a running motion only the target changes.
    package mutating func step(to newLevel: Int, at time: Double) {
        guard !fingerDown else { return }
        advanceSpring(to: time)
        let target = engine.clampLevel(newLevel)
        targetLevel = target
        isSettled = false
        if reduceMotion { settle(on: target) }
    }

    // MARK: Frame

    package mutating func frame(at time: Double) -> GridZoomFrame {
        advanceSpring(to: time)
        let lowerMode = engine.effectiveContentMode(preferred: preferredMode, level: pair?.lower ?? start.level)
        func settledFrame() -> GridZoomFrame {
            GridZoomFrame(
                draws: [], content: TileContentDisplayTransition(from: lowerMode, to: lowerMode, progress: 0),
                warm: [], isSettled: true)
        }
        guard !isSettled else { return settledFrame() }
        let shown = reduceMotion ? Double(shownLevel) : level
        var lower = min(engine.levelCount - 2, max(0, Int(shown.rounded(.down))))
        if let pair, shown == Double(pair.lower) || shown == Double(pair.lower + 1) { lower = pair.lower }
        var warm: [Int] = []
        if pair?.lower != lower {
            guard let built = makePair(lower: lower) else {
                settle(on: targetLevel ?? engine.clampLevel(Int(shown.rounded())))
                return settledFrame()
            }
            pair = built
            var visible = Set<Int>()
            for slot in built.slots {
                if let source = slot.source, slot.from.intersects(viewport) { visible.insert(source) }
                if let target = slot.target, slot.to.intersects(viewport) { visible.insert(target) }
            }
            warm = Array(visible)
        }
        guard let pair else { return settledFrame() }
        let u = shown - Double(lower)
        if !fingerDown, let targetLevel, level == Double(targetLevel), velocity == 0 {
            isSettled = true
            return settledFrame()
        }
        return GridZoomFrame(
            draws: draws(of: pair, position: u),
            content: TileContentDisplayTransition(
                from: engine.effectiveContentMode(preferred: preferredMode, level: lower),
                to: engine.effectiveContentMode(preferred: preferredMode, level: lower + 1),
                progress: CGFloat(u)),
            warm: warm, isSettled: false)
    }

    // MARK: Motion

    private mutating func settle(on target: Int) {
        targetLevel = target
        scrubOrigin = Double(target)
        shownLevel = target
        velocity = 0
        isSettled = true
    }

    private var angularFrequency: Double { 2 * Double.pi / max(0.05, tuning.springResponse) }

    /// Moves the level toward its target.
    private mutating func advanceSpring(to time: Double) {
        let dt = max(0, time - (lastTime ?? time))
        lastTime = time
        guard !fingerDown, !isSettled, let targetLevel, dt > 0 else { return }
        let target = Double(targetLevel)
        let omega = angularFrequency
        let offset = scrubOrigin - target
        let drive = velocity + omega * offset
        let decay = exp(-omega * dt)
        scrubOrigin = target + (offset + drive * dt) * decay
        velocity = (drive - omega * (offset + drive * dt)) * decay
        let top = Double(engine.levelCount - 1)
        if scrubOrigin >= top {
            scrubOrigin = top
            velocity = min(0, velocity)
        }
        if abs(scrubOrigin - target) < tuning.settleDistance, abs(velocity) < tuning.settleSpeed {
            scrubOrigin = target
            velocity = 0
            shownLevel = targetLevel
        }
    }

    // MARK: Lattice

    private struct Key: Hashable, Comparable {
        let row: Int
        let column: Int
        static func < (a: Key, b: Key) -> Bool { (a.row, a.column) < (b.row, b.column) }
    }

    private struct Slot: Sendable {
        let from: CGRect
        let to: CGRect
        let source: Int?
        let target: Int?
        /// A missing side can borrow the next photo in that row while the grid moves.
        /// Keep it separate so a whole level never shows an extra strip in its outer margin.
        let continuation: Int?
        let delay: Double
    }

    private struct Pair: Sendable {
        let lower: Int
        // A row continuation can repeat the held index. Only the original slot holds the gesture.
        let fromAnchor: CGRect
        let toAnchor: CGRect
        let slots: [Slot]
    }

    /// The slots of the levels `lower` and `lower + 1`, keyed by their row and column relative to the held photo.
    private func makePair(lower: Int) -> Pair? {
        typealias Side = (slots: [Key: (index: Int, rect: CGRect)], anchor: CGRect, pitch: CGFloat, columns: Int)
        func side(_ lv: Int) -> Side? {
            let state = state(forLevel: lv)
            let own = bounds[lv]
            let plan = engine.framePlan(
                level: lv, viewportSize: own.viewport(height: viewport.height),
                scrollOffset: CGPoint(x: 0, y: state.scrollY), overscan: tuning.overscan * viewport.height,
                columnPhase: state.columnPhase)
            guard let held = plan.visibleSlots.first(where: { $0.index == heldIndex }) else { return nil }
            var slots = [Key: (index: Int, rect: CGRect)](minimumCapacity: plan.visibleSlots.count)
            for slot in plan.visibleSlots {
                slots[Key(row: slot.row - held.row, column: slot.column - held.column)] =
                    (slot.index, own.translate(slot.viewportRect))
            }
            return (slots, own.translate(held.viewportRect), plan.pitch, plan.columns)
        }
        guard let a = side(lower), let b = side(lower + 1) else { return nil }
        func place(_ key: Key, _ side: Side) -> CGRect {
            side.slots[key]?.rect
                ?? side.anchor.offsetBy(dx: CGFloat(key.column) * side.pitch, dy: CGFloat(key.row) * side.pitch)
        }
        let slots = Set(a.slots.keys).union(b.slots.keys).sorted().map { key in
            let source = a.slots[key]?.index
            let target = b.slots[key]?.index
            var continuation: Int?
            if !reduceMotion, source == nil || target == nil {
                let columns = source == nil ? a.columns : b.columns
                let index = heldIndex + key.row * columns + key.column
                if (0..<engine.totalItems).contains(index) { continuation = index }
            }
            let distance = abs(CGFloat(key.row)) * (a.pitch + b.pitch) / max(1, viewport.height)
            return Slot(
                from: place(key, a), to: place(key, b), source: source, target: target,
                continuation: continuation, delay: tuning.rowSpread * max(0, 1 - distance))
        }
        return Pair(lower: lower, fromAnchor: a.anchor, toAnchor: b.anchor, slots: slots)
    }

    private func overstretchScale(of pair: Pair, progress: CGFloat) -> CGFloat {
        guard progress < 0, pair.fromAnchor.width > 0 else { return 1 }
        let side = gridInterpolatedRect(from: pair.fromAnchor, to: pair.toAnchor, progress: progress).width
        return side / pair.fromAnchor.width
    }

    private func frameRect(from: CGRect, to: CGRect, progress: CGFloat, overstretchScale: CGFloat) -> CGRect {
        guard progress < 0 else { return gridInterpolatedRect(from: from, to: to, progress: progress) }
        return CGRect(
            x: anchorPoint.x + (from.minX - anchorPoint.x) * overstretchScale,
            y: anchorPoint.y + (from.minY - anchorPoint.y) * overstretchScale,
            width: from.width * overstretchScale,
            height: from.height * overstretchScale)
    }

    private func draws(of pair: Pair, position u: Double) -> [GridZoomDraw] {
        let p = CGFloat(u)
        let scale = overstretchScale(of: pair, progress: p)
        let window = max(1e-6, tuning.exchangeEnd - tuning.exchangeStart - tuning.rowSpread)
        var lastDelay = -1.0
        var exchange = 0.0
        var out: [GridZoomDraw] = []
        out.reserveCapacity(pair.slots.count)
        for slot in pair.slots {
            let rect = frameRect(from: slot.from, to: slot.to, progress: p, overstretchScale: scale)
            guard rect.intersects(viewport) else { continue }
            if slot.delay != lastDelay {
                lastDelay = slot.delay
                exchange = Double(gridSmoothstep(CGFloat((u - tuning.exchangeStart - slot.delay) / window)))
            }
            let continuation = u > 0 && u < 1 ? slot.continuation : nil
            switch (slot.source ?? continuation, slot.target ?? continuation) {
            case (let source?, let target?):
                if source == target || exchange <= 0 {
                    out.append(GridZoomDraw(index: source, rect: rect))
                } else if exchange >= 1 {
                    out.append(GridZoomDraw(index: target, rect: rect))
                } else {
                    out.append(GridZoomDraw(index: source, rect: rect, incoming: target, exchange: exchange))
                }
            case (let source?, nil):
                if u < 1, exchange < 1 { out.append(GridZoomDraw(index: source, rect: rect, alpha: 1 - exchange)) }
            case (nil, let target?):
                if u > 0, exchange > 0 { out.append(GridZoomDraw(index: target, rect: rect, alpha: exchange)) }
            case (nil, nil):
                break
            }
        }
        return out
    }
}
