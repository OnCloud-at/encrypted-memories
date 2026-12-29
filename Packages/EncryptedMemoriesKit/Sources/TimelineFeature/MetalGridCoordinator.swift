import AppKit
import CoreGraphics
import GridCore
import MediaFeedCore
import MetalGridComposeCore
import MetalGridTextureAppKitAdapter
import MetalGridTextureCore
import MetalKit
import MetalRenderingCore
import PhotosCore
import TimelineCore
import simd

/// Bridges scroll position + geometry + texture cache + renderer for the Metal grid. It is the
/// `MTKView` delegate: every frame it reads the clip view's scroll origin, queries the visible square
/// slots from the canonical `SquareTileGridEngine`, uploads a bounded number of newly-available
/// thumbnails, draws the viewport, and emits diagnostics. Only items intersecting the (overscan-expanded)
/// visible rect are ever touched - never the whole library.
@MainActor
final class MetalGridCoordinator: NSObject, MTKViewDelegate {
    private let renderer: MetalGridRenderer
    private(set) var gridAccent = MetalGridAccent(.white)
    let cache: MetalGridTextureCache<PhotoUID>
    private var memoryPressureRegistration: MemoryPressureRegistration?
    private var dataSource: MetalGridDataSource
    private let budget: MetalGridBudget
    let gridProfile: GridLevelProfile
    private var fillOrder: GridFillOrder = .newestBottomTrailing

    /// Fired once for each installed data source when a frame draws its first resident visible thumbnail.
    var onContentReady: (() -> Void)?
    var onContentInvalidated: (() -> Void)?
    private weak var connectedReadinessProxy: GridProxy<PhotoUID>?
    func connectReadinessProxy(_ proxy: GridProxy<PhotoUID>?, revision: UInt64) {
        if connectedReadinessProxy !== proxy {
            connectedReadinessProxy?.invalidatePendingContentReady()
            connectedReadinessProxy = proxy
            contentReadyReported = false
            if proxy != nil { requestRedraw() }
        }
        onContentReady = { [weak proxy] in proxy?.reportContentReady(revision: revision) }
        onContentInvalidated = { [weak proxy] in proxy?.invalidatePendingContentReady() }
    }

    private var contentReadyReported = false
    var allowsPlaceholderContentReady = false {
        didSet { if oldValue != allowsPlaceholderContentReady { requestRedraw() } }
    }
    private var firstContentReadyLogged = false
    private var placeholderPulse = MetalGridPlaceholderPulse(
        reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    private var placeholderScroll = MetalGridPlaceholderScrollTracker<PhotoUID>()
    /// Notifies the shell while the grid is presenting a live resize.
    var liveResizeChanged: ((Bool) -> Void)?
    /// One-shot cold-start `[FirstContent]` trace state for the first on-screen frame with real visible cells.
    private var firstContentTraced = false
    private var firstGridFrameAt: CFTimeInterval = 0

    var onRequestRedraw: (() -> Void)?
    private(set) var lastRenderOutcome: GridRenderOutcome = .skippedNoSurface
    private var frameEncodingFailed = false

    weak var clipView: NSClipView?
    weak var metalView: MTKView?

    var level: Int {  // clamped to the injected engine ladder in didSet
        didSet {
            level = engine.clampLevel(level)
            if level != oldValue { onContentSizeChange?(contentSize()) }
        }
    }

    // MARK: - Canonical geometry engine
    //
    // `SquareTileGridEngine` owns slot geometry, metrics, content size, visible queries, hit testing, and
    // anchor-preserving zoom plans. The coordinator converts its frame plans into Metal draw groups.
    private(set) var engine: SquareTileGridEngine {
        didSet { if engine != oldValue { endZoom(.layoutChanged) } }
    }

    // MARK: - Level change

    /// A layout change invalidates the origin but does not stop the trackpad sending momentum.
    enum ZoomEnd { case settled, layoutChanged, interrupted }

    /// One Mac level change owns both its motion and the trackpad input.
    private struct Zoom {
        var session: GridZoomSession?
        var cursor: CGPoint = .zero
        var pinchBase = 0.0
        var magnification: CGFloat = 0
        var lock: (origin: CGPoint?, releasedAt: CFTimeInterval?)?
    }

    private var zoom = Zoom()
    var isZoomActive: Bool { zoom.session != nil }
    var gestureAnchorIndex: Int? { zoom.session?.heldIndex }
    var pinchActive: Bool { isZoomActive && zoom.lock != nil && zoom.lock?.releasedAt == nil }

    func pinchScrollOrigin(at time: CFTimeInterval = CACurrentMediaTime()) -> CGPoint? {
        guard let lock = zoom.lock else { return nil }
        if !isZoomActive, let release = lock.releasedAt, time - release >= 0.6 { return nil }
        return lock.origin
    }

    func blocksPinchMomentum(at time: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        guard let release = zoom.lock?.releasedAt else { return false }
        return time - release < 1.5
    }

    /// The committed geometry becomes actionable only when its first settled frame succeeds.
    private(set) var zoomActions = GridZoomActionGate()

    func blocksPhotoPress() -> Bool { zoomActions.blocksPress(requestFrame: requestRedraw) }

    /// True while the level change moves without input.
    var zoomIsAnimating: Bool { zoom.session?.isAnimating ?? false }
    /// Called when a level change settles or is interrupted.
    var onZoomSettled: (() -> Void)?

    // MARK: - Camera column phase
    //
    // During a live zoom, the phase places the anchor in the cursor's column and persists across settled
    // queries. A nil phase selects the canonical bottom-right fill order.
    private var committedPhase: Int?
    func currentPhase() -> Int? { committedPhase }
    /// Explicit navigation starts from the canonical phase and accepts fresh scroll input.
    func resetForNavigation() {
        endZoom()
        committedPhase = nil
        requestRedraw()
    }

    // MARK: - Content display mode
    //
    // The toggle changes only thumbnail fitting. It does not change slot geometry, content size, hit testing,
    // anchor state, or phase. Normal levels keep the user's preference; overview levels use square fill.
    private(set) var preferredNormalLevelContentMode: TileContentDisplayMode = .initial
    private var contentModeTransition:
        (from: TileContentDisplayMode, to: TileContentDisplayMode, startedAt: CFTimeInterval)?
    private let contentModeTransitionDuration: CFTimeInterval = 0.22

    /// The mode actually used to fit content at `level`: the preference where the level supports it, else
    /// squareFillCrop (the only mode the overview levels offer).
    func effectiveDisplayMode(for level: Int) -> TileContentDisplayMode {
        engine.effectiveContentMode(preferred: preferredNormalLevelContentMode, level: level)
    }
    var effectiveDisplayMode: TileContentDisplayMode { effectiveDisplayMode(for: level) }

    /// Returns whether a level supports both thumbnail content modes.
    func aspectToggleAvailable(for level: Int) -> Bool { engine.contentModeToggleAvailable(level: level) }
    var aspectToggleAvailable: Bool { aspectToggleAvailable(for: level) }

    /// Set the normal-level content-mode preference. This changes only the next frame's thumbnail fit.
    func setPreferredNormalLevelContentMode(_ mode: TileContentDisplayMode) {
        guard mode != preferredNormalLevelContentMode else { return }
        let previous = effectiveDisplayMode
        preferredNormalLevelContentMode = mode
        let current = effectiveDisplayMode
        if previous != current {
            contentModeTransition = (previous, current, CACurrentMediaTime())
        }
        requestRedraw()
    }

    /// Called when the content size changes (level / width) so the host can resize the document view.
    var onContentSizeChange: ((CGSize) -> Void)?

    // Diagnostics state
    #if DEBUG
        private var lastPerfDiagnosticsLog: CFTimeInterval = 0
    #endif

    /// True when some visible cell still lacks a real texture - the host keeps ticking redraws while this
    /// holds (so placeholders swap to thumbnails without needing a scroll), and goes idle once false.
    /// Forced false while the resident texture budget is saturated: those placeholders cannot fill until
    /// the window changes, and scroll/zoom/image-arrival all trigger their own redraws, so ticking would
    /// only busy-spin the display link.
    private(set) var hasPendingVisibleThumbnails = false

    // MARK: - Level-aware upload sizing
    //
    // Thumbnails upload at the on-screen slot's native pixel size (slot points × display backing scale).
    // Sparse levels saturate at the adapter's `maxTexturePixels`. The sizing math lives in
    // `GridCore.GridTextureUploadSizing`; this host supplies the current slot side and backing scale.

    /// Live display backing scale (drawable px per point), refreshed from the MTKView each frame: 2 on a Retina
    /// display, 1 on a non-Retina external monitor. 2 is a safe default until the first `draw(in:)`.
    private var backingScale: CGFloat = 2
    /// Supersampling headroom over a slot's native pixel size when choosing upload resolution. > 1 spends a
    /// little VRAM to cut minification shimmer on the mip-less grid textures; at sparse levels the result
    /// saturates at `maxTexturePixels` anyway, so those keep full quality.
    private static let uploadPixelsHeadroom: CGFloat = 1.25
    /// Never upload a thumbnail below this, even for a physically tiny dense-overview slot - a crispness floor.
    private static let uploadPixelsFloor = 96

    /// Native slot pixels clamped to the adapter cap. A moving grid supplies the slot it is drawing.
    private func effectiveUploadPixels(slotSide: CGFloat? = nil) -> Int {
        let side = slotSide ?? engine.resolvedMetrics(level: level, width: layoutWidth).slotSide
        return GridTextureUploadSizing.uploadPixels(
            slotSidePoints: side,
            backingScale: backingScale,
            headroom: Self.uploadPixelsHeadroom,
            floor: Self.uploadPixelsFloor,
            cap: cache.maxTexturePixels
        )
    }

    /// Wires the composer's upload/upgrade work into this host's `Grid` signpost category so the
    /// `streamTextures.upload` / `streamTextures.upgrade` Instruments intervals survive the extraction.
    private lazy var composeSignposts = MetalGridComposeSignposts(
        uploadInterval: { PhotoPerformanceSignposts.grid.interval("streamTextures.upload", $0) },
        upgradeInterval: { PhotoPerformanceSignposts.grid.interval("streamTextures.upgrade", $0) }
    )

    init?(
        device: MTLDevice, dataSource: MetalGridDataSource, budget: MetalGridBudget = .default,
        gridProfile: GridLevelProfile, fillOrder: GridFillOrder = .newestBottomTrailing,
        memoryGovernor: MemoryPressureGovernor? = nil
    ) {
        let texturePolicy = AppKitMetalGridTexturePolicies.policy(budget: budget)
        guard let renderer = MetalGridRenderer(device: device),
            let cache = AppKitMetalGridTextureCacheFactory.makeCache(
                device: device,
                policy: texturePolicy
            ) as MetalGridTextureCache<PhotoUID>?
        else { return nil }
        self.renderer = renderer
        self.cache = cache
        self.dataSource = dataSource
        self.budget = budget
        self.gridProfile = gridProfile
        self.fillOrder = fillOrder
        self.level = gridProfile.defaultLevel
        self.engine = SquareTileGridEngine(
            sectionCounts: dataSource.sectionCounts, profile: gridProfile,
            fillOrder: fillOrder)
        super.init()
        rebuildIndex()
        // Register the GPU texture cache with the injected memory governor (nil in tests). Keep the token
        // until coordinator teardown so a discarded coordinator cannot leave a stale responder behind.
        memoryPressureRegistration = memoryGovernor?.register { [weak self] tier in
            self?.cache.setResidencyPressureScale(tier.budgetScale)
            self?.requestRedraw()
        }
    }

    deinit {
        let registration = memoryPressureRegistration
        Task { @MainActor in
            registration?.end()
        }
    }

    func setDataSource(_ newSource: MetalGridDataSource, preservingColumnPhase: Bool = false) {
        invalidateContentReadiness()
        if dataSource !== newSource { placeholderScroll.reset() }
        let sameOrder = dataSource.sectionCounts == newSource.sectionCounts && dataSource.flatUIDs == newSource.flatUIDs
        dataSource = newSource
        newSource.updateUploadBadges(uploadBadges)
        // A metadata refresh keeps the exact engine, index and phase. A reorder can change the held
        // photo even when the new grid has the same number of rows and columns.
        if !sameOrder {
            endZoom(.layoutChanged)
            rebuildIndex(preservingColumnPhase: preservingColumnPhase)
        }
        onContentSizeChange?(contentSize())
        requestRedraw()
    }

    func invalidateContentReadiness() {
        contentReadyReported = false
        onContentInvalidated?()
    }

    func setFillOrder(_ newFillOrder: GridFillOrder) {
        guard fillOrder != newFillOrder else { return }
        fillOrder = newFillOrder
        rebuildIndex()
        onContentSizeChange?(contentSize())
        requestRedraw()
    }

    var totalItems: Int { dataSource.flatUIDs.count }
    var orderedUIDs: [PhotoUID] { dataSource.flatUIDs }
    var gridProfileID: String { gridProfile.id }

    func setUserInteractionActive(_ active: Bool, owner: ThumbnailInteractionOwner) {
        dataSource.setUserInteractionActive(active, owner: owner)
    }

    // MARK: - Production decorations and selection state

    /// When true, selection outlines plus favorite/check and duration/RAW overlays are drawn for visible cells.
    var decorationsEnabled = false
    private(set) var selectedUIDs: Set<PhotoUID> = []
    private(set) var favoriteUIDs: Set<PhotoUID> = []
    private(set) var uploadBadges = PendingUploadBadges.empty
    private var contentEpochs = PendingContentEpochTracker()
    private var handovers = PendingHandoverTracker()
    private let uploadBadgeAnimator = GridUploadBadgeAnimator<PhotoUID>()
    /// The last frame asked the feed for thumbnails; the first frame without demand tells the feed once.
    private var hasVisibleDemand = false
    private(set) var selectionMode = false
    private var indexByUID: [PhotoUID: Int] = [:]

    // Avoid redraws for unchanged selection and favorite state.
    func setSelection(_ uids: Set<PhotoUID>) {
        guard uids != selectedUIDs else { return }
        selectedUIDs = uids
        requestRedraw()
    }
    func setFavorites(_ uids: Set<PhotoUID>) {
        guard uids != favoriteUIDs else { return }
        favoriteUIDs = uids
        requestRedraw()
    }
    /// The grid left the screen: local downloads it asked for stop, and the next visible frame asks again.
    func retireLocalDemand() {
        hasVisibleDemand = false
        dataSource.retireLocalDemand()
    }

    /// The data source redraws when a badge changes.
    func setUploadBadges(_ badges: PendingUploadBadges) {
        guard badges != uploadBadges else { return }
        uploadBadges = badges
        dataSource.updateUploadBadges(badges)
        for handover in handovers.newHandovers(in: badges.handovers) {
            cache.adoptTexture(from: handover.local, to: handover.remote)
            uploadBadgeAnimator.adopt(from: handover.local, to: handover.remote)
        }
        let changed = contentEpochs.changes(in: badges.contentEpochs)
        if !changed.isEmpty {
            invalidateContentReadiness()
            cache.markStale(changed)
            requestRedraw()
        }
    }
    func setSelectionMode(_ on: Bool) {
        guard on != selectionMode else { return }
        selectionMode = on
        requestRedraw()
    }
    func requestRedraw() { onRequestRedraw?() }

    private func rebuildIndex(preservingColumnPhase: Bool = false) {
        var map: [PhotoUID: Int] = [:]
        map.reserveCapacity(dataSource.flatUIDs.count)
        for (i, uid) in dataSource.flatUIDs.enumerated() { map[uid] = i }
        indexByUID = map
        // Rebuild the canonical engine from the new section structure.
        var next = SquareTileGridEngine(
            sectionCounts: dataSource.sectionCounts, profile: gridProfile, fillOrder: fillOrder)
        next.topInset = topBarInset
        engine = next
        if !preservingColumnPhase { committedPhase = nil }  // A prior phase may not fit changed membership.
    }

    func flatIndex(forUID uid: PhotoUID) -> Int? { indexByUID[uid] }
    func uid(atFlatIndex index: Int) -> PhotoUID? {
        let uids = dataSource.flatUIDs
        return (index >= 0 && index < uids.count) ? uids[index] : nil
    }

    /// The photo cell + its flat index under a content-space point (for click/selection).
    func hitTestCell(contentPoint: CGPoint) -> (flatIndex: Int, uid: PhotoUID)? {
        let width = layoutWidth
        guard !zoomActions.isBlocked, width > 1,
            let slot = engine.hitTest(
                contentPoint: contentPoint, level: level, width: width, columnPhase: currentPhase()),
            let uid = uid(atFlatIndex: slot.index)
        else { return nil }
        return (slot.index, uid)
    }

    /// Drag-out owns only the visible photo interior; its edge remains available for marquee.
    func hitTestDragOut(contentPoint: CGPoint) -> (flatIndex: Int, uid: PhotoUID)? {
        guard let hit = hitTestCell(contentPoint: contentPoint),
            let slot = cellRect(flatIndex: hit.flatIndex)
        else { return nil }
        let image = thumbnailImage(for: hit.uid)
        let pixels = image.map { CGSize(width: $0.width, height: $0.height) } ?? slot.size
        let visible = TileContentFitter.fit(
            slotRect: slot, mediaPixelSize: pixels, displayMode: effectiveDisplayMode
        ).contentRect
        return GridDragIntentPolicy.startsDragOut(at: contentPoint, visiblePhotoRect: visible) ? hit : nil
    }

    /// The content-space rectangle of the cell at a flat index (for drag ghosts). Nil when the
    /// engine has no layout for that index yet.
    func cellRect(flatIndex: Int) -> CGRect? {
        let width = layoutWidth
        guard width > 1 else { return nil }
        return engine.slotRect(flatIndex: flatIndex, level: level, width: width, columnPhase: currentPhase())
    }

    /// The decoded thumbnail for a uid (drag ghost imagery). Nil while the tile is not yet cached.
    func thumbnailImage(for uid: PhotoUID) -> CGImage? {
        dataSource.image(for: uid)
    }

    /// The UIDs whose cells intersect a content-space rect - the marquee (drag-rectangle) selection set.
    func uids(intersecting contentRect: CGRect) -> Set<PhotoUID> {
        let width = layoutWidth
        guard width > 1 else { return [] }
        let slots = engine.slots(intersecting: contentRect, level: level, width: width, columnPhase: currentPhase())
        return Set(slots.compactMap { uid(atFlatIndex: $0.index) })
    }

    var levelCount: Int { engine.levelCount }
    func clampLevel(_ l: Int) -> Int { engine.clampLevel(l) }

    // MARK: - Level change (driven by the host)

    /// Commands keep the anchor. A new pinch elsewhere starts from the committed grid.
    @discardableResult
    func beginZoom(holding point: CGPoint, trigger: GridZoomTrigger) -> Bool {
        if trigger == .pinch, let session = zoom.session, !session.holdsPhoto(at: point) { endZoom() }
        if !isZoomActive, !startZoom(holding: point, trigger: trigger) { return false }
        if trigger == .pinch, let session = zoom.session, let clipView {
            zoom.lock = (clipView.bounds.origin, nil)
            zoom.pinchBase = session.scrubOrigin
            zoom.magnification = 0
            scrubZoom(toLevel: session.scrubOrigin)
        }
        return true
    }

    private func startZoom(holding point: CGPoint, trigger: GridZoomTrigger) -> Bool {
        guard let clip = clipView, clip.bounds.width > 1, clip.bounds.height > 1 else { return false }
        let scrollY = clip.bounds.origin.y
        guard
            let session = GridZoomSession(
                engine: engine, bounds: renderBounds(forLevel:), viewportHeight: clip.bounds.height,
                start: GridZoomState(level: level, columnPhase: currentPhase(), scrollY: scrollY), anchor: point,
                preferredMode: preferredNormalLevelContentMode, reduceMotion: placeholderPulse.reduceMotion)
        else { return false }
        zoomActions.isBlocked = true
        zoom = Zoom(session: session, cursor: point)
        GridZoomAnchorLog.begin(
            trigger: trigger, cursorViewportPoint: point,
            cursorContentPoint: CGPoint(x: point.x - leadingObstructionInset, y: point.y + scrollY),
            hoveredIndexAtBegin: indexUnderCursorViewport(point), transactionAnchorIndex: session.heldIndex,
            level: level)
        return true
    }

    /// Returns the item under a point of the viewport (render space) in the current settled grid.
    func indexUnderCursorViewport(_ vp: CGPoint) -> Int? {
        let width = layoutWidth
        guard width > 1 else { return nil }
        let scrollY = clipView?.bounds.origin.y ?? 0
        return engine.hitTest(
            contentPoint: CGPoint(x: vp.x - leadingObstructionInset, y: vp.y + scrollY), level: level, width: width,
            columnPhase: currentPhase())?
            .index
    }

    func magnify(by delta: CGFloat) {
        guard pinchActive else { return }
        zoom.magnification += delta
        let steps = GridPinchDensityPolicy.continuousLevelDelta(magnification: zoom.magnification)
        scrubZoom(toLevel: zoom.pinchBase - Double(steps))
    }

    /// A pinch moves the level. `raw` may lie outside the ladder.
    func scrubZoom(toLevel raw: Double) {
        zoom.session?.scrub(toLevel: raw, at: CACurrentMediaTime())
        requestRedraw()
    }

    /// The pinch ends. Commits the level it settles on and returns the scroll offset of that level.
    func releaseZoom(cancelled: Bool, at time: CFTimeInterval = CACurrentMediaTime()) -> CGFloat? {
        guard pinchActive, let target = zoom.session?.release(at: time, cancelled: cancelled) else { return nil }
        zoom.lock?.releasedAt = time
        return commitZoom(toLevel: target)
    }

    /// A button, a key or a menu command. Commits the level and returns its scroll offset; nil while a pinch
    /// holds the grid.
    func stepZoom(to newLevel: Int) -> CGFloat? {
        zoom.session?.step(to: newLevel, at: CACurrentMediaTime())
        guard let target = zoom.session?.targetLevel else { return nil }
        return commitZoom(toLevel: target)
    }

    /// Never restart the suppression interval. Only a natural settle keeps the old position.
    func endZoom(_ reason: ZoomEnd = .interrupted) {
        let previous = zoom
        zoom = Zoom()
        if reason != .interrupted, let release = previous.lock?.releasedAt {
            zoom.lock = (reason == .settled ? previous.lock?.origin : nil, release)
        }
        guard let session = previous.session else { return }
        GridZoomAnchorLog.postCommit(
            cursorViewportPoint: previous.cursor,
            indexUnderCursorAfterCommit: indexUnderCursorViewport(previous.cursor),
            transactionAnchorIndex: session.heldIndex,
            scrollY: clipView?.bounds.origin.y ?? 0, phase: currentPhase())
        onZoomSettled?()
    }

    private func commitZoom(toLevel target: Int) -> CGFloat? {
        guard let state = zoom.session?.state(forLevel: target) else { return nil }
        committedPhase = state.columnPhase
        zoom.lock?.origin = CGPoint(x: 0, y: state.scrollY)
        level = state.level
        if zoom.session?.isSettled == true { endZoom(.settled) }
        requestRedraw()
        return state.scrollY
    }

    #if DEBUG
        private var lastResizeDiagTime: Date = .distantPast
    #endif
    /// Rebase the viewport after a resize. Level, phase, mode, columns, and gap remain unchanged; slot size and
    /// content height use the new width. The host applies the returned scroll before the next frame.
    /// Rebase using old and new screen-space viewport frames so the engine can preserve the moved-edge anchor.
    func rebaseForViewportChange(
        oldFrame: CGRect, newFrame: CGRect, oldScrollY: CGFloat,
        wasBottomPinned: Bool
    ) -> GridViewportResizeResult? {
        let count = totalItems
        guard count > 0 else { return nil }
        let lvl = level
        let phase = currentPhase()
        let delta = GridViewportResizeDelta(old: oldFrame, new: newFrame)
        let anchorFractionY = resizeAnchorFraction(for: delta)
        let input = GridViewportResizeInput(
            oldViewportFrame: oldFrame, newViewportFrame: newFrame, oldScrollY: oldScrollY,
            level: lvl, committedPhase: phase, itemCount: count,
            wasBottomPinned: wasBottomPinned,
            anchorFractionY: anchorFractionY)
        #if DEBUG
            let t0 = Date()
        #endif
        let r = engine.rebasedScrollOffsetForViewportChange(input)  // cheap: 1 anchorItem + 1 slotRect
        #if DEBUG
            logResizeDiagnostics(
                result: r, delta: delta, oldFrame: oldFrame, newFrame: newFrame, oldScrollY: oldScrollY,
                level: lvl, phase: phase, wasBottomPinned: wasBottomPinned,
                layoutMs: Date().timeIntervalSince(t0) * 1000)
        #endif
        return r
    }

    #if DEBUG
        /// Throttled `[GridResize]` and `[MetalGridPerf]` lines for a live resize. Only the DEBUG console prints
        /// them; the support export does not list these events.
        private func logResizeDiagnostics(
            result r: GridViewportResizeResult, delta: GridViewportResizeDelta, oldFrame: CGRect, newFrame: CGRect,
            oldScrollY: CGFloat, level lvl: Int, phase: Int?, wasBottomPinned: Bool, layoutMs: Double
        ) {
            // Throttle diagnostics during live drags because layout runs once per frame.
            let now = Date()
            if now.timeIntervalSince(lastResizeDiagTime) > 0.33 {
                lastResizeDiagTime = now
                let reason: String =
                    wasBottomPinned
                    ? "bottomPinned"
                    : (delta.widthChanged && delta.movedLeftEdge && !delta.heightChanged)
                        ? "sidebarWidth"
                        : (delta.heightChanged && delta.movedTopEdge && !delta.movedBottomEdge)
                            ? "windowHeightTopEdge"
                            : (delta.heightChanged && delta.movedBottomEdge && !delta.movedTopEdge)
                                ? "windowHeightBottomEdge"
                                : (delta.widthChanged && !delta.heightChanged)
                                    ? "windowWidth"
                                    : delta.heightChanged ? "windowResizeUnknownEdge" : "unknown"
                let oldVP = CGSize(width: max(oldFrame.width, 1), height: max(oldFrame.height, 0))
                let newVP = CGSize(width: max(newFrame.width, 1), height: max(newFrame.height, 0))
                let mOld = engine.resolvedMetrics(level: lvl, width: oldVP.width)
                let mNew = engine.resolvedMetrics(level: lvl, width: newVP.width)
                let oldContent = engine.contentSize(level: lvl, width: oldVP.width, columnPhase: phase)
                let visBefore = Set(
                    engine.framePlan(
                        level: lvl, viewportSize: oldVP, scrollOffset: CGPoint(x: 0, y: oldScrollY), overscan: 0,
                        columnPhase: phase
                    ).visibleSlots.map(\.index))
                let visAfter = Set(
                    engine.framePlan(
                        level: lvl, viewportSize: newVP, scrollOffset: CGPoint(x: 0, y: r.newScrollY), overscan: 0,
                        columnPhase: phase
                    ).visibleSlots.map(\.index))
                let anchorVY: CGFloat = newVP.height * r.anchorFractionY  // the normalized anchor's viewport y
                GridResizeLog.begin(
                    reason: reason, oldFrame: oldFrame, newFrame: newFrame, delta: delta, level: lvl, phase: phase,
                    wasBottomPinned: wasBottomPinned, result: r, anchorViewportY: anchorVY,
                    oldScrollY: oldScrollY, oldContentSize: oldContent)
                GridResizeLog.end(result: r, anchorViewportYAfter: anchorVY)
                GridResizeLog.validation(
                    visibleBefore: visBefore.count, visibleAfter: visAfter.count,
                    visibleOverlap: visBefore.intersection(visAfter).count,
                    columnsBefore: mOld.columns, columnsAfter: mNew.columns,
                    slotSideBefore: mOld.slotSide, slotSideAfter: mNew.slotSide, gapBefore: mOld.gap, gapAfter: mNew.gap
                )
                // Metrics and content size are recomputed only when the width changes.
                MetalGridPerfLog.resizeFrame(
                    layoutMs: layoutMs, visibleSlotCount: visAfter.count, renderQuadCount: visAfter.count,
                    textureUploadCount: cache.uploadsThisFrame, widthChanged: delta.widthChanged,
                    heightChanged: delta.heightChanged, metricsRecomputed: delta.widthChanged,
                    contentSizeRecomputed: delta.widthChanged)
            }
        }
    #endif

    /// Runtime policy for resize/sidebar animation: hold the stationary vertical edge when one is obvious.
    /// Width-only changes (window side drag / sidebar reveal) preserve the viewport top so resizing clips or
    /// reveals instead of re-centering the camera every frame. The engine remains generic; this is host policy.
    private func resizeAnchorFraction(for delta: GridViewportResizeDelta) -> CGFloat {
        if delta.heightChanged {
            if delta.movedBottomEdge && !delta.movedTopEdge { return 0 }
            if delta.movedTopEdge && !delta.movedBottomEdge { return 1 }
            return 0.5
        }
        return 0
    }

    /// A photo's cell rect in content coordinates at the current level/width (nil if unknown).
    func cellContentRect(forUID uid: PhotoUID) -> CGRect? {
        guard let index = indexByUID[uid] else { return nil }
        guard let slot = cellContentRect(forFlatIndex: index) else { return nil }
        guard cache.isResident(uid) else { return slot }
        let texture = cache.texture(for: uid)
        return TileContentFitter.fit(
            slotRect: slot,
            mediaPixelSize: CGSize(width: texture.width, height: texture.height),
            displayMode: effectiveDisplayMode
        ).contentRect
    }

    func cellContentRect(forFlatIndex index: Int) -> CGRect? {
        let width = layoutWidth
        guard width > 1 else { return nil }
        return engine.slotRect(flatIndex: index, level: level, width: width, columnPhase: currentPhase())
    }

    /// Whether the current level shows month/year labels (the dense overview levels).
    var showsMonthLabels: Bool { engine.metrics(level: level).monthLabels }

    var scrollOriginY: CGFloat { clipView?.bounds.origin.y ?? 0 }
    var viewportSize: CGSize { metalView?.bounds.size ?? clipView?.bounds.size ?? .zero }

    // MARK: - Leading obstruction inset
    //
    // The Metal surface remains full-width, while the engine lays out the grid in the unobscured region. The
    // inset drives layout width, final render translation, and event exclusion. Engine calculations use layout
    // space; the inset is applied once when draw slots are translated to render space.
    /// The sidebar obstruction width (points) - the floating sidebar's leading safe-area inset. Set by the host.
    var sidebarObstructionInset: CGFloat = 0 {
        didSet { if sidebarObstructionInset != oldValue { requestRedraw() } }
    }

    /// The window's translucent toolbar height. Mirrored onto the engine's `topInset` so the first grid row rests
    /// below the toolbar instead of under it (set by the host, plumbed from `MainView`). Re-applied on every
    /// engine rebuild (`rebuildIndex`) so a data change never silently drops it.
    var topBarInset: CGFloat = 0 {
        didSet {
            if topBarInset != oldValue {
                engine.topInset = topBarInset
                requestRedraw()
            }
        }
    }
    /// Additional leading space for normal levels while the sidebar is visible.
    var normalLevelLeadingGap: CGFloat = 0 {
        didSet {
            if normalLevelLeadingGap != oldValue {
                onContentSizeChange?(contentSize())
                requestRedraw()
            }
        }
    }
    /// Effective leading inset for a level, including the sidebar obstruction and normal-level margins.
    func effectiveLeadingInset(forLevel lvl: Int) -> CGFloat {
        leadingInset(forLevel: lvl, sidebar: sidebarObstructionInset)
    }
    /// The leading inset of a level beside a sidebar that covers `sidebar` points. The gap grows with the first points
    /// of the sidebar, so the inset has no step while the sidebar moves in or out.
    private func leadingInset(forLevel lvl: Int, sidebar: CGFloat) -> CGFloat {
        let gap = engine.metrics(level: lvl).monthLabels ? 0 : min(normalLevelLeadingGap, sidebar)
        return sidebar + gap + gridHorizontalMargin(forLevel: lvl)
    }
    /// Standard outer margin for normal levels. It stays constant across those levels so a transition does not
    /// change layout width while computing its anchor.
    private func gridHorizontalMargin(forLevel lvl: Int) -> CGFloat {
        engine.metrics(level: lvl).monthLabels ? 0 : Self.standardOuterMargin
    }
    /// The constant outer gutter (points) for the normal photo levels - see `gridHorizontalMargin` for why it must
    /// not vary by level.
    static let standardOuterMargin = SquareTileGridEngine.standardOuterMargin
    /// Render/layout bounds for one level. The source of the insets stays adapter-owned; the mapping itself is a
    /// pure GridCore value so overview boundaries can resolve source and target independently.
    func renderBounds(forLevel lvl: Int) -> GridRenderBounds {
        GridRenderBounds(
            fullWidth: fullViewportWidth,
            leadingInset: effectiveLeadingInset(forLevel: lvl),
            trailingInset: gridHorizontalMargin(forLevel: lvl)
        )
    }
    /// Effective inset for the current level.
    var leadingObstructionInset: CGFloat { renderBounds(forLevel: level).leadingInset }
    /// The full on-screen viewport width in render space.
    private var fullViewportWidth: CGFloat { metalView?.bounds.width ?? clipView?.bounds.width ?? 0 }
    /// Width used by the engine for a level. Overview levels are edge-to-edge; normal levels use the outer margin.
    func layoutWidth(forLevel lvl: Int) -> CGFloat {
        renderBounds(forLevel: lvl).layoutWidth
    }
    /// Width used by engine, anchor, phase, and column calculations for the current level.
    var layoutWidth: CGFloat { layoutWidth(forLevel: level) }
    /// The viewport the engine lays out in: `layoutWidth` × full height.
    var layoutViewportSize: CGSize { renderBounds(forLevel: level).viewport(height: viewportSize.height) }

    /// Translates layout-space slots into render space and applies the leading inset once.
    private func renderTranslate(_ slots: [GridRenderSlot]) -> [GridRenderSlot] {
        renderBounds(forLevel: level).translate(slots)
    }

    /// Visible cells (flat index + content rect) for the accessibility provider / header positioning.
    func visibleCells() -> [(flatIndex: Int, rect: CGRect)] {
        guard let clip = clipView, metalView != nil, layoutWidth > 1 else { return [] }
        let plan = engine.framePlan(
            level: level, viewportSize: layoutViewportSize, scrollOffset: clip.bounds.origin, overscan: 0,
            columnPhase: currentPhase())
        return plan.visibleSlots.map { ($0.index, $0.slotRect) }
    }

    func contentSize() -> CGSize {
        let width = layoutWidth
        guard width > 1 else { return .zero }
        // Height follows layout width. The document view remains full-width so pointer events cover the rendered
        // surface; the host excludes the obstructed region.
        let height = engine.contentSize(level: level, width: width, columnPhase: currentPhase()).height
        return CGSize(width: fullViewportWidth, height: height)
    }

    // MARK: - Resize presentation (window edge and sidebar)
    //
    // Width changes retain the current level's fixed columns and phase, whether a window edge or a sidebar moves. Resolve only visible rows with
    // canonical gaps and the release camera, including rows exposed beyond the initial snapshot. Height-only
    // changes slide that snapshot. Thumbnail streaming remains live throughout either presentation.

    private(set) var presentationResizeActive = false
    /// The sidebar width that the presentation draws beside. A window resize leaves it as the gesture found it; a
    /// moving sidebar changes it frame by frame. Both then show the settled layout of the current width.
    var presentationSidebarInset: CGFloat = 0
    private var presentationStartLayoutWidth: CGFloat = 1
    /// Settled slots captured at gesture start for the height-only presentation.
    private var presentationSnapshotSlots: [GridRenderSlot] = []
    private var presentationSnapshotDisplayMode: TileContentDisplayMode = .initial
    /// Item under the viewport center at resize start, or -1 when no item was captured.
    private var presentationCenterAnchorIndex = -1
    private var presentationCenterAnchorFracY: CGFloat = 0.5
    /// Whether the resize began at the newest end and should stay there.
    private var presentationResizeBottomPinned = false
    /// The clip scroll captured at gesture start, which the vertical settle counter-scrolls from.
    private(set) var presentationStartScrollY: CGFloat = 0
    /// Vertical presentation offset applied by the host during a height resize. Zero for horizontal-only changes.
    var presentationVerticalShift: CGFloat = 0

    /// True only when the presentation can run (no zoom / transition / dissolve / commit in flight).
    var canPresentResize: Bool {
        !isZoomActive
    }

    /// Captures the settled grid geometry used during live resize.
    private func captureSnapshot() {
        guard let clip = clipView, let view = metalView else { return }
        let viewportSize = view.bounds.size
        let w = layoutWidth
        let scrollY = clip.bounds.origin.y
        let phase = currentPhase()
        let overscan = max(budget.overscanFraction, 1.5) * viewportSize.height
        let lvp = CGSize(width: w, height: viewportSize.height)
        let plan = engine.framePlan(
            level: level, viewportSize: lvp, scrollOffset: CGPoint(x: 0, y: scrollY), overscan: overscan,
            columnPhase: phase)
        presentationSnapshotSlots = renderTranslate(
            plan.visibleSlots.map {
                GridRenderSlot(index: $0.index, column: $0.column, row: $0.row, rect: $0.viewportRect)
            })
        presentationSnapshotDisplayMode = effectiveDisplayMode
        presentationStartLayoutWidth = w
        presentationSidebarInset = sidebarObstructionInset
        presentationStartScrollY = scrollY
    }

    /// Begin the live horizontal-resize presentation: snapshot the settled slots once and capture the item at the
    /// viewport bottom so it stays pinned there through the scale. Idempotent within a gesture.
    func beginPresentationResize() {
        guard !presentationResizeActive, let clip = clipView, let view = metalView else { return }
        guard canPresentResize else { return }
        let viewportSize = view.bounds.size
        guard viewportSize.width > 1, viewportSize.height > 1 else { return }
        // Keep the last row bottom-pinned at the newest edge. Otherwise preserve the viewport center.
        presentationResizeBottomPinned = Self.resizeIsBottomPinned(
            scrollY: clip.bounds.origin.y,
            contentHeight: contentSize().height,
            viewportHeight: viewportSize.height)
        captureCenterAnchor()
        captureSnapshot()
        presentationVerticalShift = 0
        presentationResizeActive = true
    }

    /// Capture the item under the viewport centre (+ its in-cell Y fraction) so a window resize keeps it pinned at
    /// the centre through the scale and re-centres it on release (Apple-style: the thing you look at stays put).
    private func captureCenterAnchor() {
        guard let clip = clipView, let view = metalView else {
            presentationCenterAnchorIndex = -1
            return
        }
        let w = layoutWidth
        let scrollY = clip.bounds.origin.y
        let viewportHeight = view.bounds.height
        if let a = engine.anchorItem(
            nearContentPoint: CGPoint(x: w / 2, y: scrollY + viewportHeight / 2),
            level: level, width: w, columnPhase: currentPhase())
        {
            presentationCenterAnchorIndex = a.flatIndex
            presentationCenterAnchorFracY = a.localFraction.y
        } else {
            presentationCenterAnchorIndex = -1
        }
    }

    /// Settled scroll that re-centers the captured center anchor at the current layout width.
    func centerAnchoredScroll(width: CGFloat? = nil) -> CGFloat {
        guard presentationCenterAnchorIndex >= 0, let view = metalView else { return presentationStartScrollY }
        let viewportHeight = view.bounds.height
        let resolvedWidth = width ?? layoutWidth
        let y = engine.anchoredScrollOffsetY(
            flatIndex: presentationCenterAnchorIndex, relInCellY: presentationCenterAnchorFracY,
            contentFractionY: 0.5, viewportPointY: viewportHeight / 2, level: level, width: resolvedWidth,
            columnPhase: currentPhase())
        return engine.clampScrollOffsetY(
            y, level: level, width: resolvedWidth, viewportHeight: viewportHeight, columnPhase: currentPhase())
    }

    /// Scroll of a width or corner resize at `width`. A resize that began at the newest end stays at the end of the
    /// content; any other keeps the captured item in the center.
    func windowResizeReleaseScrollY(width: CGFloat? = nil) -> CGFloat {
        guard presentationResizeBottomPinned, let view = metalView else { return centerAnchoredScroll(width: width) }
        return engine.clampScrollOffsetY(
            .greatestFiniteMagnitude, level: level, width: width ?? layoutWidth, viewportHeight: view.bounds.height,
            columnPhase: currentPhase())
    }

    /// End the presentation; the host syncs the clip to `centerAnchoredScroll()` and redraws the settled grid.
    func endPresentationResize() {
        presentationResizeActive = false
        presentationSnapshotSlots = []
        presentationVerticalShift = 0
    }

    /// Presents the window-resize snapshot geometry while keeping thumbnail streaming live.
    private func drawPresentationResize(to target: MetalGridDrawableTarget, viewportSize: CGSize, now: CFTimeInterval) {
        let scaled = resizePresentationSlots(viewportSize: viewportSize)
        let flatUIDs = dataSource.flatUIDs
        let (visibleUIDs, overscanUIDs) = MetalGridFrameComposer.classifyVisibility(
            slots: scaled,
            flatUIDs: flatUIDs,
            viewportSize: viewportSize
        )
        let pendingVisibleQualityUpgrade = streamTextures(
            visibleUIDs: visibleUIDs,
            overscanUIDs: overscanUIDs,
            allowUpgrade: true,
            now: now
        )
        updatePlaceholderPulse(visibleUIDs: visibleUIDs, now: now)
        let realCount = renderRealSlots(
            to: target,
            slots: Self.viewportDrawSlots(scaled, viewportSize: viewportSize),
            visibleUIDs: visibleUIDs,
            flatUIDs: flatUIDs,
            viewportSize: viewportSize,
            now: now
        )
        let activeReveal = hasActiveAnimation(in: visibleUIDs, now: now)
        hasPendingVisibleThumbnails =
            activeReveal
            || (!cache.residencySaturatedThisFrame && pendingVisibleQualityUpgrade)
        publishLightDiagnostics(
            phase: "liveResize",
            visibleCount: visibleUIDs.count,
            overscanCount: overscanUIDs.count,
            realCount: realCount,
            cellCount: scaled.count,
            now: now
        )
    }

    /// Keep item rows and columns while using the same fixed gaps and bounded camera as mouse-up.
    /// Height-only dragging retains its existing counter-scroll presentation.
    func resizePresentationSlots(viewportSize: CGSize) -> [GridRenderSlot] {
        let viewportHeight = viewportSize.height
        let inset = leadingInset(forLevel: level, sidebar: presentationSidebarInset)
        // Subtract the right gutter too (the left gutter is already folded into `inset`): otherwise the snapshot
        // scales to fill width−inset and the standard outer margin vanishes during the drag (photos stick to the
        // right edge), then snaps back when the settled grid (which has the margin) renders on release.
        let curLayoutW = max(1, viewportSize.width - inset - gridHorizontalMargin(forLevel: level))
        if abs(curLayoutW - presentationStartLayoutWidth) > 0.5 {
            let scrollY = windowResizeReleaseScrollY(width: curLayoutW)
            // A fixed-column plan preserves placement and covers rows newly exposed by a large shrink.
            // Query only the viewport plus bounded overscan; never resolve each captured item separately.
            let plan = engine.framePlan(
                level: level, viewportSize: CGSize(width: curLayoutW, height: viewportHeight),
                scrollOffset: CGPoint(x: 0, y: scrollY),
                overscan: max(budget.overscanFraction, 1.5) * viewportHeight, columnPhase: currentPhase())
            return plan.visibleSlots.map { slot in
                GridRenderSlot(
                    index: slot.index, column: slot.column, row: slot.row,
                    rect: slot.viewportRect.offsetBy(dx: inset, dy: 0))
            }
        }
        let k = curLayoutW / max(1, presentationStartLayoutWidth)
        let dy = presentationVerticalShift  // VERTICAL counter-scroll (pure-vertical only); tiles keep their size
        let anchorY = presentationResizeBottomPinned ? viewportHeight : viewportHeight / 2
        let scaled = presentationSnapshotSlots.map { s in
            GridRenderSlot(
                index: s.index, column: s.column, row: s.row,
                rect: Self.presentationScaledRect(s.rect, scale: k, insetX: inset, anchorY: anchorY).offsetBy(
                    dx: 0, dy: dy))
        }
        return scaled
    }

    /// Scales a viewport rectangle about its left inset and horizontal anchor.
    ///
    /// The anchored content stays fixed and cells remain square. A scale of `1` is the identity.
    nonisolated static func presentationScaledRect(
        _ r: CGRect, scale k: CGFloat, insetX: CGFloat, anchorY: CGFloat
    ) -> CGRect {
        CGRect(
            x: insetX + (r.minX - insetX) * k,
            y: anchorY + (r.minY - anchorY) * k,
            width: r.width * k,
            height: r.height * k)
    }

    /// The vertical counter-scroll slide (viewport pixels, y-down) for a height change of `dH` (= startH − curH,
    /// shrink positive). The dragging edge clips the majority; the opposite edge gives up fraction `f`. A bottom-
    /// edge drag slides up by f·dH (older rows leave the top); a top-edge drag slides up by (1−f)·dH (the bottom
    /// stays put). Zero anchors the dragged edge. One anchors the opposite edge.
    nonisolated static func verticalCounterScrollShift(dH: CGFloat, topEdgeDrag: Bool, fraction f: CGFloat) -> CGFloat {
        topEdgeDrag ? -(1 - f) * dH : -f * dH
    }

    /// Returns whether the scroll is close enough to the newest end to preserve bottom pinning.
    nonisolated static func resizeIsBottomPinned(
        scrollY: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat
    ) -> Bool {
        let maxScroll = max(0, contentHeight - viewportHeight)
        return scrollY >= maxScroll - 2
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        onContentSizeChange?(contentSize())
    }

    func draw(in view: MTKView) {
        lastRenderOutcome = .skippedNoSurface
        guard let clip = clipView else { return }
        let viewportSize = view.bounds.size
        guard viewportSize.width > 1, viewportSize.height > 1 else { return }
        guard let target = MetalGridDrawableTarget(view: view) else {
            lastRenderOutcome = .noDrawable
            return
        }
        frameEncodingFailed = false
        defer {
            lastRenderOutcome =
                frameEncodingFailed ? .encodingFailed : .drawn(hasPendingWork: hasPendingVisibleThumbnails)
        }
        // Refresh the display backing scale from the live drawable (invariant to window size - the ratio is the
        // Retina factor). Set before any early-returning branch so every path that reaches `streamTextures`
        // sizes uploads against the current display.
        if view.bounds.width > 0, view.drawableSize.width > 0 {
            backingScale = max(1, view.drawableSize.width / view.bounds.width)
        }
        let now = CACurrentMediaTime()
        // During a live resize, present the gesture-start snapshot without re-resolving its grid.
        if presentationResizeActive {
            drawPresentationResize(to: target, viewportSize: viewportSize, now: now)
            return
        }
        if let frame = zoom.session?.frame(at: now) {
            guard frame.isSettled else {
                drawZoomFrame(frame, to: target, viewportSize: viewportSize, now: now)
                return
            }
            endZoom(.settled)
        }
        // Settled rendering draws the engine's frame plan.
        drawEngineFrame(to: target, clip: clip, viewportSize: viewportSize, now: now)
    }

    // MARK: - Level change render

    private func drawZoomFrame(
        _ frame: GridZoomFrame, to target: MetalGridDrawableTarget, viewportSize: CGSize, now: CFTimeInterval
    ) {
        let flatUIDs = dataSource.flatUIDs
        let pixels = effectiveUploadPixels(slotSide: frame.draws.first?.rect.width)
        if !frame.warm.isEmpty, cache.residencyPressureScale > 0 {
            // Only the visible exchange below needs to load at critical pressure.
            let mode = effectiveDisplayMode.rawValue
            let requests = frame.warm.compactMap { index -> ThumbnailRequest? in
                guard flatUIDs.indices.contains(index), !cache.isResident(flatUIDs[index]) else { return nil }
                return ThumbnailRequest(uid: flatUIDs[index], pixelSize: pixels, cropMode: mode)
            }
            dataSource.prefetchWarm(requests)
        }
        let uids = MetalGridFrameComposer.visibleIDs(draws: frame.draws, flatUIDs: flatUIDs)
        streamTextures(visibleUIDs: uids, overscanUIDs: [], uploadPixels: pixels, now: now)
        updatePlaceholderPulse(visibleUIDs: uids, now: now)
        let output = MetalGridFrameComposer.buildZoomGroups(
            frame: frame, flatUIDs: flatUIDs, cache: cache,
            cornerRadius: GridVisualConstants.thumbnailCornerRadius, decorations: productionDecorations(), now: now,
            placeholderPulse: placeholderPulse, canRetryPlaceholder: dataSource.canRetryThumbnail)
        evictTexturesToBudget()
        if renderer.render(to: target, viewportSize: viewportSize, groups: output.groups) {
            didRenderVisible(uids)
        } else {
            frameEncodingFailed = true
        }
        hasPendingVisibleThumbnails = hasActiveAnimation(in: uids, now: now)
        publishLightDiagnostics(
            phase: "zoom", visibleCount: uids.count, overscanCount: 0, realCount: output.realCount,
            cellCount: frame.draws.count, now: now)
    }

    /// Receives the flat index of the photo that anchors the visible area (the first photo row below the toolbar)
    /// whenever it changes. Nil while nobody listens, so the frame path skips the lookup.
    var onTopVisibleIndexChange: ((Int?) -> Void)? {
        didSet { lastTopVisibleIndex = nil }
    }
    private var lastTopVisibleIndex: Int?

    /// One pass over the slots this frame already resolved, without allocation.
    private func reportTopVisibleIndex(in visibleSlots: [GridSlot], viewportHeight: CGFloat) {
        guard let onTopVisibleIndexChange else { return }
        let top = PhotoPerformanceSignposts.grid.interval("scrollDateLabel.anchor") {
            GridScrollAnchorPolicy.anchor(
                among: visibleSlots, visibleTop: topBarInset, visibleBottom: viewportHeight, frame: \.viewportRect)?
                .index
        }
        guard top != lastTopVisibleIndex else { return }
        lastTopVisibleIndex = top
        onTopVisibleIndexChange(top)
    }

    // MARK: - Engine render

    /// Resolves a `GridFramePlan` and draws its square slots at the native scroll origin, including AppKit's
    /// temporary elastic range.
    private func drawEngineFrame(
        to target: MetalGridDrawableTarget, clip: NSClipView, viewportSize: CGSize, now: CFTimeInterval
    ) {
        let overscan = budget.overscanFraction * viewportSize.height
        // Render in viewport space: the engine's content-space `GridSlot.slotRect` is mapped to a viewport rect.
        let plan = PhotoPerformanceSignposts.grid.interval("framePlan") {
            engine.framePlan(
                level: level, viewportSize: layoutViewportSize, scrollOffset: clip.bounds.origin, overscan: overscan,
                columnPhase: currentPhase())
        }
        reportTopVisibleIndex(in: plan.visibleSlots, viewportHeight: viewportSize.height)
        let slots = renderTranslate(
            plan.visibleSlots.map {
                GridRenderSlot(index: $0.index, column: $0.column, row: $0.row, rect: $0.viewportRect)
            })

        let flatUIDs = dataSource.flatUIDs
        let (visibleUIDs, overscanUIDs) = MetalGridFrameComposer.classifyVisibility(
            slots: slots, flatUIDs: flatUIDs, viewportSize: viewportSize)
        // Settled frames can upgrade carried-over textures.
        let pendingVisibleQualityUpgrade = streamTextures(
            visibleUIDs: visibleUIDs, overscanUIDs: overscanUIDs, allowUpgrade: true, now: now)
        updatePlaceholderPulse(visibleUIDs: visibleUIDs, now: now)
        let realCount = renderRealSlots(
            to: target, slots: Self.viewportDrawSlots(slots, viewportSize: viewportSize),
            visibleUIDs: visibleUIDs, flatUIDs: flatUIDs, viewportSize: viewportSize, now: now)
        if !frameEncodingFailed { zoomActions.isBlocked = false }
        // Missing images wake the host when they arrive. Quality upgrades can still need a later frame.
        let activeReveal = hasActiveAnimation(in: visibleUIDs, now: now)
        hasPendingVisibleThumbnails =
            activeReveal
            || (!cache.residencySaturatedThisFrame && pendingVisibleQualityUpgrade)
        publishLightDiagnostics(
            phase: "settled",
            visibleCount: visibleUIDs.count, overscanCount: overscanUIDs.count,
            realCount: realCount, cellCount: slots.count, now: now)
    }

    /// Resident images are cover-filled inside square slots. Missing thumbnails leave the uniform clear surface.
    nonisolated static func viewportDrawSlots(_ slots: [GridRenderSlot], viewportSize: CGSize) -> [GridRenderSlot] {
        MetalGridFrameComposer.viewportDrawSlots(slots, viewportSize: viewportSize)
    }

    @discardableResult
    private func renderRealSlots(
        to target: MetalGridDrawableTarget,
        slots: [GridRenderSlot],
        visibleUIDs: [PhotoUID],
        flatUIDs: [PhotoUID],
        viewportSize: CGSize,
        now: TimeInterval = CACurrentMediaTime()
    ) -> Int {
        let transition = activeContentModeTransition()
        let (groups, realCount) = PhotoPerformanceSignposts.grid.interval("buildRealGroups") {
            MetalGridFrameComposer.buildGroups(
                slots: slots, flatUIDs: flatUIDs, cache: cache, displayMode: effectiveDisplayMode,
                cornerRadius: GridVisualConstants.thumbnailCornerRadius, decorations: productionDecorations(),
                contentTransition: transition, now: now, placeholderPulse: placeholderPulse,
                canRetryPlaceholder: dataSource.canRetryThumbnail)
        }
        evictTexturesToBudget()
        guard renderer.render(to: target, viewportSize: viewportSize, groups: groups) else {
            frameEncodingFailed = true
            return realCount
        }
        didRenderVisible(visibleUIDs)
        if transition != nil { requestRedraw() }
        return realCount
    }

    private func activeContentModeTransition() -> TileContentDisplayTransition? {
        guard let transition = contentModeTransition else { return nil }
        let elapsed = CACurrentMediaTime() - transition.startedAt
        let progress = min(1, max(0, elapsed / contentModeTransitionDuration))
        if progress >= 1 {
            contentModeTransition = nil
            return nil
        }
        return TileContentDisplayTransition(
            from: transition.from,
            to: transition.to,
            progress: CGFloat(progress)
        )
    }

    func setPlaceholderReduceMotion(_ enabled: Bool) {
        if placeholderPulse.setReduceMotion(enabled) { requestRedraw() }
    }

    func beginPlaceholderScroll() {
        placeholderScroll.began(visibleIDs: visiblePlaceholderUIDs())
    }

    func endPlaceholderScroll(isVisible: Bool) {
        if placeholderScroll.ended(
            visibleIDs: visiblePlaceholderUIDs(), isVisible: isVisible, reduceMotion: placeholderPulse.reduceMotion,
            isLoading: isLoadingPlaceholder, pulse: &placeholderPulse)
        {
            requestRedraw()
        }
    }

    private func visiblePlaceholderUIDs() -> [PhotoUID] {
        let ids = dataSource.flatUIDs
        return visibleCells().compactMap { cell in
            ids.indices.contains(cell.flatIndex) ? ids[cell.flatIndex] : nil
        }
    }

    /// The grid is hidden or detached: pending readiness is void and the next loading tile starts a new sweep.
    func presentationSuspended() {
        cache.evictToBudget(visibleOnly: true)
        invalidateContentReadiness()
        placeholderScroll.reset()
        placeholderPulse.restart()
    }

    /// A known-photo placeholder may reveal fresh metadata. Other callers retain the resident-thumbnail gate.
    func didRenderVisible(_ uids: [PhotoUID]) {
        guard !contentReadyReported,
            MetalGridFrameComposer.hasPresentableFirstContent(
                visibleIDs: uids, allowsPlaceholders: allowsPlaceholderContentReady,
                isKnown: { self.indexByUID[$0] != nil }, isResident: cache.isResident)
        else { return }
        var resident = 0
        for uid in uids where cache.isResident(uid) { resident += 1 }
        contentReadyReported = true
        if !firstContentReadyLogged {
            firstContentReadyLogged = true
            let elapsedMs = firstGridFrameAt > 0 ? (CACurrentMediaTime() - firstGridFrameAt) * 1000 : 0
            PhotoDiagnostics.shared.emit(
                "FirstContent",
                [
                    "event": "ready", "visible": "\(uids.count)", "resident": "\(resident)",
                    "elapsedMs": String(format: "%.0f", elapsedMs), "level": "\(level)", "phase": "coldStart",
                ])
        }
        onContentReady?()
    }

    /// A thumbnail fading in, an upload badge moving, a progressing upload or the placeholder sweep keeps the
    /// grid drawing frames.
    func hasActiveAnimation(in uids: [PhotoUID], now: CFTimeInterval) -> Bool {
        let ramReadyMissing = uids.reduce(into: 0) { count, uid in
            if !cache.isResident(uid), dataSource.hasImage(for: uid) { count += 1 }
        }
        return cache.hasActiveThumbnailReveal(in: uids, now: now)
            || uploadBadgeAnimator.isAnimating(uids, now: now)
            || placeholderPulse.isAnimating
            || MetalGridFrameComposer.hasProgressingVisibleUploads(cache: cache, ramReadyMissing: ramReadyMissing)
    }

    private func isLoadingPlaceholder(_ uid: PhotoUID) -> Bool {
        indexByUID[uid] != nil && !cache.isResident(uid) && dataSource.canRetryThumbnail(for: uid)
    }

    func updatePlaceholderPulse(visibleUIDs: [PhotoUID], now: CFTimeInterval) {
        placeholderPulse.update(visible: visibleUIDs, now: now, isLoading: isLoadingPlaceholder)
    }

    func updateAppearance(clearColor: MTLClearColor, dark: Bool, highContrast: Bool, accent: MetalGridAccent) {
        gridAccent = accent
        placeholderPulse.setAppearance(dark: dark, highContrast: highContrast)
        renderer.clearColor = clearColor
        requestRedraw()
    }

    private func productionDecorations() -> MetalGridDecorations<PhotoUID>? {
        guard decorationsEnabled else { return nil }
        // One time for the whole frame, so every badge of the frame animates in step.
        let frameTime = CACurrentMediaTime()
        return MetalGridDecorations(
            accent: gridAccent,
            selectionMode: selectionMode,
            selected: selectedUIDs,
            favorites: favoriteUIDs,
            overlay: { [dataSource] uid in dataSource.thumbnailOverlay(for: uid) },
            uploadBadgeFrame: { [uploadBadgeAnimator] uid, badge in
                uploadBadgeAnimator.frame(for: uid, target: badge, now: frameTime)
            }
        )
    }
}

// MARK: - Canonical render helpers (shared by the engine draw path)

extension MetalGridCoordinator {
    /// Returns the shared slot-size-derived corner radius.
    private func cellRadius(_ base: Float, cell: CGRect) -> Float {
        MetalGridFrameComposer.cellRadius(base: CGFloat(base), cell: cell)
    }

    // MARK: Texture streaming (visible-first upload + off-main warm)

    @discardableResult
    func streamTextures(
        visibleUIDs: [PhotoUID],
        overscanUIDs: [PhotoUID],
        allowUpgrade: Bool = false,
        uploadPixels: Int? = nil,
        now: TimeInterval = CACurrentMediaTime()
    ) -> Bool {
        // Streaming policy is shared with the iOS host. This adapter supplies upload sizing, warm requests, and
        // cache state.
        let uploadPixels = uploadPixels ?? effectiveUploadPixels()
        let result = MetalGridFrameComposer.stream(
            cache: cache,
            visibleIDs: visibleUIDs,
            overscanIDs: overscanUIDs,
            effectiveUploadPixels: uploadPixels,
            allowUpgrade: allowUpgrade,
            now: now,
            hasImage: { [dataSource] uid in dataSource.hasImage(for: uid) },
            canRetry: { [dataSource] uid in dataSource.canRetryThumbnail(for: uid) },
            needsSharperSource: { [dataSource] uid in dataSource.needsSharperSource(for: uid, pixels: uploadPixels) },
            provideImage: { [dataSource] uid in dataSource.image(for: uid) },
            signposts: composeSignposts
        )
        let pendingVisibleQualityUpgrade = result.pendingVisibleQualityUpgrade
        PhotoDiagnostics.shared.emitDebug(
            "ThumbViewport",
            fields: {
                let visibleResident = visibleUIDs.reduce(into: 0) { count, uid in
                    if cache.isResident(uid) { count += 1 }
                }
                let retryableMissing = visibleUIDs.reduce(into: 0) { count, uid in
                    if !cache.isResident(uid), dataSource.canRetryThumbnail(for: uid) { count += 1 }
                }
                return [
                    "level": "\(level)",
                    "visible": "\(visibleUIDs.count)",
                    "resident": "\(visibleResident)",
                    "missing": "\(visibleUIDs.count - visibleResident)",
                    "retryableMissing": "\(retryableMissing)",
                    "overscan": "\(overscanUIDs.count)",
                    "warm": "\(result.warm.count)",
                    "uploads": "\(cache.uploadsThisFrame)",
                    "deferredUploads": "\(cache.deferredUploadsThisFrame)",
                    "pendingUpgrade": "\(pendingVisibleQualityUpgrade)",
                ]
            }, throttleSeconds: 0.25, throttleKey: "frame")
        if !result.warm.isEmpty {
            let requests = result.warm.map {
                ThumbnailRequest(uid: $0, pixelSize: uploadPixels, cropMode: effectiveDisplayMode.rawValue)
            }
            dataSource.warm(requests)
            hasVisibleDemand = true
        } else if hasVisibleDemand {
            hasVisibleDemand = false
            dataSource.endVisibleDemand()
        }
        // Duration lives in encrypted metadata, not the timeline enumeration. Ask only for already-resident
        // visible videos; the shared resolver debounces until the viewport is stable, so this never competes
        // with thumbnail fill during fast scrolling.
        dataSource.resolveOverlays(for: visibleUIDs.filter { cache.isResident($0) })
        // Record the first visible frame and the first resident thumbnail for diagnostics.
        if !firstContentTraced, !visibleUIDs.isEmpty {
            firstContentTraced = true
            firstGridFrameAt = CACurrentMediaTime()
            let missing = visibleUIDs.reduce(into: 0) { $0 += cache.isResident($1) ? 0 : 1 }
            PhotoDiagnostics.shared.emit(
                "FirstContent",
                [
                    "event": "gridFrame", "visible": "\(visibleUIDs.count)", "missing": "\(missing)",
                    "resident": "\(visibleUIDs.count - missing)", "level": "\(level)", "phase": "coldStart",
                ])
        }
        return pendingVisibleQualityUpgrade
    }

    private func evictTexturesToBudget() {
        PhotoPerformanceSignposts.grid.interval("evictToBudget") {
            cache.evictToBudget()
        }
    }

    private func publishLightDiagnostics(
        phase: String, visibleCount: Int, overscanCount: Int, realCount: Int,
        cellCount: Int, now: CFTimeInterval
    ) {
        #if DEBUG
            guard now - lastPerfDiagnosticsLog >= 0.5 else { return }
            lastPerfDiagnosticsLog = now
            let stats = MetalGridStats.frame(
                visibleCount: visibleCount,
                overscanCount: overscanCount,
                realCount: realCount,
                cellCount: cellCount,
                textureUploads: cache.uploadsThisFrame,
                textureUploadBytes: cache.uploadBytesThisFrame,
                deferredTextureUploads: cache.deferredUploadsThisFrame,
                textureUploadMs: cache.uploadMsThisFrame,
                evictions: cache.evictionsThisFrame,
                evictMs: cache.evictMsThisFrame,
                residentBytes: cache.residentBytes,
                residentTextureCount: cache.residentCount,
                pinnedTextureCount: cache.pinnedCount,
                textureCapacity: cache.residencyCapacity,
                pinnedTextureOverflow: cache.pinnedOverflow,
                residentByteBudget: cache.residentByteBudget,
                uploadByteBudget: cache.uploadByteBudgetPerFrame,
                byteBudgetOverflow: cache.byteBudgetOverflow,
                residencySaturated: cache.residencySaturatedThisFrame,
                drawCalls: renderer.lastDrawCalls,
                textureBinds: renderer.lastTextureBinds,
                instanceCount: renderer.lastInstanceCount,
                drawMs: renderer.lastEncodeMs,
                gpuMs: renderer.lastGpuMs
            )
            PhotoDiagnostics.shared.emit(
                "MetalGridPerf",
                [
                    "phase": phase,
                    "level": "\(level)",
                    "visible": "\(stats.visibleItems)",
                    "overscan": "\(stats.overscanItems)",
                    "real": "\(stats.realTextureItems)",
                    "placeholder": "\(stats.placeholderItems)",
                    "drawCalls": "\(stats.drawCalls)",
                    "textureBinds": "\(stats.textureBinds)",
                    "instances": "\(stats.instanceCount)",
                    "drawMs": String(format: "%.2f", stats.drawMs),
                    "gpuMs": String(format: "%.2f", stats.gpuMs),
                    "uploads": "\(stats.textureUploads)",
                    "uploadBytes": "\(stats.textureUploadBytes)",
                    "deferredUploads": "\(stats.deferredTextureUploads)",
                    "uploadMs": String(format: "%.2f", stats.textureUploadMs),
                    "evictions": "\(stats.evictions)",
                    "evictMs": String(format: "%.2f", stats.evictMs),
                    "residentTextures": "\(stats.residentTextureCount)",
                    "pinnedTextures": "\(stats.pinnedTextureCount)",
                    "textureCapacity": "\(stats.textureCapacity)",
                    "pinnedOverflow": "\(stats.pinnedTextureOverflow)",
                    "encodedSlots": "\(stats.encodedSlotItems)",
                    "residentMB": String(format: "%.2f", Double(stats.memoryEstimateBytes) / 1_048_576),
                    "residentBudgetMB": String(format: "%.0f", Double(stats.residentByteBudget) / 1_048_576),
                    "uploadBudgetBytes": "\(stats.uploadByteBudget)",
                    "byteBudgetOverflow": "\(stats.byteBudgetOverflow)",
                    "residencySaturated": "\(stats.residencySaturated)",
                    "effectivePixels": "\(cache.effectiveMaxTexturePixels)",
                    "upgrades": "\(cache.upgradesThisFrame)",
                    "directUploads": "\(cache.directUploadsThisFrame)",
                    "normalizedUploads": "\(cache.normalizedUploadsThisFrame)",
                ])
        #endif
    }
}
