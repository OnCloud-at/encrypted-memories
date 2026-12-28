import CoreGraphics

/// The smoothstep curve `3t^2 - 2t^3` of `x` clamped into 0...1: zero slope at both ends.
package func gridSmoothstep(_ x: CGFloat) -> CGFloat {
    let t = min(max(x, 0), 1)
    return t * t * (3 - 2 * t)
}

/// Linear slot geometry. Callers supply easing or elastic over-travel.
package func gridInterpolatedRect(from: CGRect, to: CGRect, progress: CGFloat) -> CGRect {
    CGRect(
        x: from.minX + (to.minX - from.minX) * progress,
        y: from.minY + (to.minY - from.minY) * progress,
        width: from.width + (to.width - from.width) * progress,
        height: from.height + (to.height - from.height) * progress)
}

/// Scales a rectangle while keeping the anchor fixed in viewport coordinates.
package func gridScaledRect(_ rect: CGRect, scale: CGFloat, around anchor: CGPoint) -> CGRect {
    CGRect(
        x: anchor.x + (rect.minX - anchor.x) * scale,
        y: anchor.y + (rect.minY - anchor.y) * scale,
        width: rect.width * scale,
        height: rect.height * scale)
}

/// One horizontal mapping for slot placement, queries and zoom.
package struct GridColumnGeometry: Equatable, Sendable {
    package let columns: Int
    package let side: CGFloat
    package let gap: CGFloat

    package var pitch: CGFloat { side + gap }

    package init(columns: Int, gap: CGFloat, width: CGFloat) {
        self.columns = max(1, columns)
        self.gap = max(0, gap)
        side = SquareTileGridEngine.nominalSlotSide(columns: columns, gap: gap, width: width)
    }

    func rows(for count: Int, phase: Int = 0) -> Int {
        count > 0 ? (count + phase % columns + columns - 1) / columns : 0
    }

    package func origin(of column: Int) -> CGFloat {
        CGFloat(column) * pitch
    }

    package func column(at x: CGFloat) -> Int {
        guard pitch > 0, pitch.isFinite, x.isFinite else { return 0 }
        return min(max(Int(x / pitch), 0), columns - 1)
    }
}
