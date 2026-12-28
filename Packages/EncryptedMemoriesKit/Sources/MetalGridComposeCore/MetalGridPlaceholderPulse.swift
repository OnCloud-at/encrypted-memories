import GridCore

/// One bounded light sweep that every visible loading tile shares, owned by the grid host and driven per frame.
/// The sweep starts with the first visible loading tile and ends for all tiles together; it starts again after
/// the loading tiles left the screen or the grid was hidden. Every tile reads the light from this one clock, so a
/// tile that joins while the sweep runs shows the same phase as the tiles already there. Updates allocate nothing.
package struct MetalGridPlaceholderPulse {
    package static var maximumDuration: Double { 4.8 }
    /// The existing quad carries the beam, tile and outline gray levels and the beam opacity.
    private static let darkColors = SIMD4<Float>(1, 0.16, 0.48, 0.8)
    package private(set) var colors = Self.darkColors
    private(set) var exposedMarkTint: SIMD4<Float>?

    package mutating func setAppearance(dark: Bool, highContrast: Bool) {
        colors = Self.darkColors
        exposedMarkTint = nil
        if !dark {
            colors.y = 0.9
            colors.z = highContrast ? 0.2 : 0.45
            exposedMarkTint = SIMD4(colors.z, colors.z, colors.z, 1)
        }
    }

    /// The light position of a tile that does not animate.
    package static var staticLight: Float { -2 }
    private var sweepStartedAt: Double?
    package private(set) var reduceMotion: Bool
    package private(set) var isAnimating = false
    /// The animating state flipped during the latest update, so frozen layers draw once more.
    package private(set) var changed = false

    package init(reduceMotion: Bool = false) { self.reduceMotion = reduceMotion }

    package var needsLayerRedraw: Bool { isAnimating || changed }

    /// The light position every animating tile draws at `now`; `staticLight` while no sweep runs.
    package func lightPosition(now: Double) -> Float {
        guard isAnimating, let started = sweepStartedAt else { return Self.staticLight }
        return Float(GridThumbnailPlaceholderPolicy.lightPosition(at: now - started))
    }

    /// Returns whether the setting changed.
    @discardableResult
    package mutating func setReduceMotion(_ enabled: Bool) -> Bool {
        guard reduceMotion != enabled else { return false }
        reduceMotion = enabled
        return true
    }

    package mutating func update(loadingCount: Int, now: Double) {
        let was = isAnimating
        if loadingCount > 0, now.isFinite {
            if sweepStartedAt == nil { sweepStartedAt = now }
        } else {
            sweepStartedAt = nil
        }
        if let started = sweepStartedAt, now >= started, now - started < Self.maximumDuration {
            isAnimating = GridThumbnailPlaceholderPolicy.shouldAnimate(
                visibleLoadingCount: loadingCount, reduceMotion: reduceMotion)
        } else {
            isAnimating = false
        }
        changed = isAnimating != was
    }

    package mutating func update<ID>(visible: [ID], now: Double, isLoading: (ID) -> Bool) {
        var count = 0
        for id in visible where isLoading(id) { count += 1 }
        update(loadingCount: count, now: now)
    }

    /// The grid was hidden: its hidden time does not count, and the next visible loading tile starts a new sweep.
    package mutating func restart() {
        sweepStartedAt = nil
        isAnimating = false
        changed = false
    }
}
