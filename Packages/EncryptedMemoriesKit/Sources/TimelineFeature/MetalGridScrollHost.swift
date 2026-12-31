import AppKit
import DesignSystem
import GridCore
import MediaFeedCore
import MetalGridComposeCore
import MetalGridTextureAppKitAdapter
import MetalGridTextureCore
import MetalKit
import PhotosCore
import TimelineCore

/// A one-shot viewport placement applied after layout geometry becomes valid.
///   - `.preserve`: keep the current scroll position (the default for incremental data updates).
///   - `.newest`: place the viewport at the newest (bottom) end exactly once (a route's first visit / launch).
///   - `.oldest`: place bounded/read-order routes at the top-leading end exactly once.
///   - `.restore(anchor)`: re-pin a remembered photo anchor (returning to a previously-visited route so it
///     reopens exactly where the user left it).
enum GridInitialViewport: Equatable {
    case preserve
    case newest
    case oldest
    case restore(GridScrollAnchor<PhotoUID>)
}

/// A native `NSScrollView` owns scroll physics over a transparent, content-sized document spacer.
/// A viewport-sized `MetalGridView` draws only the visible items from the scroll origin.
final class MetalGridScrollHost: NSView {
    let coordinator: MetalGridCoordinator
    private let metalView: MetalGridView
    private let scrollView = MetalGridBlockingScrollView()
    private let spacer = MetalGridDocumentSpacer()
    /// The event-handling document spacer - the view that owns a native drag-out session
    /// (`beginDraggingSession` must be invoked on the view receiving the mouse events).
    var documentSpacer: NSView { spacer }

    func setPhotoContextMenu(available: @escaping () -> Bool, makeMenu: @escaping (PhotoUID) -> NSMenu?) {
        spacer.contextMenuAt = { [weak self] point in
            guard available(), let self else { return nil }
            let content = CGPoint(x: point.x - coordinator.leadingObstructionInset, y: point.y)
            guard let uid = coordinator.hitTestCell(contentPoint: content)?.uid else { return nil }
            return makeMenu(uid)
        }
    }

    private weak var wiredImageAvailabilitySource: MetalGridDataSource?

    /// Production click routing (content point, click count, modifiers).
    var onCellClick: ((CGPoint, Int, GridClickModifiers) -> Void)?
    /// Routes drag selection in engine layout coordinates.
    var onMarqueeBegan: ((GridClickModifiers) -> Void)?
    var onMarqueeChanged: ((CGRect) -> Void)?
    var onMarqueeEnded: (() -> Void)?
    /// DRAG-OUT: fired when a press crosses the marquee threshold. Receives the raw AppKit event
    /// and the press point converted to layout coordinates; returns true when a native drag-out
    /// session claimed the gesture (the spacer then suppresses marquee + click).
    var onDragOutThreshold: ((NSEvent, CGPoint) -> Bool)?
    /// The translucent selection rectangle drawn over the grid during a marquee drag (a passive overlay on the
    /// scroll document, so it scrolls with the content it's selecting).
    private let marqueeView = MetalGridMarqueeView()
    /// Fired on any viewport change (scroll / resize / level) so overlays (month labels, a11y) reposition.
    var onViewportChanged: (() -> Void)?
    /// The level the live pinch settled on - so the SwiftUI `level` binding stays in sync after a commit.
    var onZoomCommit: ((Int) -> Void)?

    /// The pre-commit level whose lingering SwiftUI `@Binding level` echo must be ignored after a host-led
    /// commit. A pinch advances `coordinator.level` to the settled level and pushes it to the binding. Until
    /// SwiftUI propagates that write, an `updateNSView` pass can deliver the stale pre-commit value and issue a
    /// second viewport-centre zoom. The guard is armed only when the level changes and is consumed by
    /// `reconcileLevelBinding`.
    /// See `LevelBindingReconciler`.
    private var pendingLevelEcho: Int?
    var levelDefaults = UserDefaults.standard
    private var fillOrder: GridFillOrder

    /// The window's translucent toolbar height, plumbed from `MainView`. Mirrored to the coordinator/engine so the
    /// first row rests below the toolbar (the engine's `contentHeight` grows by it). Re-lays content unless a
    /// resize/sidebar/zoom presentation is mid-flight (those re-apply content size on their own settle). Set once
    /// at open and effectively constant thereafter, so a plain relayout is enough - no anchor gymnastics.
    var topBarInset: CGFloat = 0 {
        didSet {
            guard abs(topBarInset - oldValue) > 0.5 else { return }
            coordinator.topBarInset = topBarInset + topAccessoryClearance
            scrollDateLabel?.setTopInset(topBarInset)
            guard !coordinator.presentationResizeActive, !coordinator.isZoomActive else { return }
            applyContentSize(coordinator.contentSize())
        }
    }
    /// The space of a host area above the first row, such as the On This Day memories, and its move.
    private var topAccessory = GridTopAccessoryMotion()
    /// The part of the host area that the engine's layout origin holds now, on top of `topBarInset`.
    private var topAccessoryClearance: CGFloat = 0
    /// Whether the grid followed the newest edge before the host area opened; nil while no area is open. A scroll or
    /// a jump of the person sets it to false.
    private var stickToBottomBeforeAccessory: Bool?

    /// Reserves `height` points above the first row for a host area that opens there. The scroll position stays, so
    /// the visible rows move down by the height and keep their order, density and selection; closing moves them back
    /// to the same place. A duration above zero moves the rows over that time on the display link.
    func setTopAccessoryHeight(_ height: CGFloat, animationDuration: TimeInterval) {
        let duration = window != nil ? animationDuration : 0
        guard topAccessory.move(to: height, duration: duration, now: CACurrentMediaTime()) else { return }
        // The area belongs to the place the person looks at: the rows move with it instead of re-pinning the newest.
        // The newest-edge pin comes back when the area has closed, unless the person scrolled or jumped meanwhile.
        if topAccessory.target > 0, stickToBottomBeforeAccessory == nil {
            stickToBottomBeforeAccessory = stickToBottom
        }
        stickToBottom = false
        if topAccessory.isMoving {
            wakeDisplayLink()
        } else {
            applyTopAccessoryClearance(topAccessory.current)
        }
    }

    private func applyTopAccessoryClearance(_ clearance: CGFloat) {
        guard clearance != topAccessoryClearance else { return }
        topAccessoryClearance = clearance
        let y = scrollView.contentView.bounds.origin.y
        coordinator.topBarInset = topBarInset + clearance
        applyContentSize(coordinator.contentSize())
        scrollClip(toY: clampedScrollY(y))
        if clearance == 0, topAccessory.target == 0, let pinned = stickToBottomBeforeAccessory {
            stickToBottomBeforeAccessory = nil
            if pinned {
                stickToBottom = true
                pinToBottom()
            }
        }
        requestFrame()
    }

    private func finishTopAccessoryMotion() {
        topAccessory.finish()
        applyTopAccessoryClearance(topAccessory.current)
    }

    /// Extra leading space between the sidebar and the grid for normal levels (L0-L3); the
    /// dense square overviews (L4-L5) go edge-to-edge. The coordinator applies it only when a sidebar is present.
    nonisolated static let normalLevelLeadingGap: CGFloat = 16

    private var streamingTick: CADisplayLink?
    private(set) var framePump = GridFramePump()
    /// The grid is laid out oldest at top-left and newest at bottom-right. It opens and re-pins at the
    /// newest edge until the user scrolls away.
    private var stickToBottom = true

    /// One-shot viewport policy installed by a route or data-source switch. The policy is consumed only after
    /// layout geometry is valid, then returns to `.preserve` so the user can scroll freely.
    private var pendingInitialViewport: GridInitialViewport = .preserve

    /// The layout viewport after the last layout or zoom commit. A change of level can move the leading edge
    /// without a window resize. Only an actual resize needs to rebase the scroll.
    private var lastViewportScreenFrame: NSRect = .zero

    /// The viewport screen frame captured at the start of the current live window resize. Used for the single
    /// settle rebase on `didEndLiveResize`. `.zero` outside a live resize.
    private var liveResizeStartFrame: NSRect = .zero
    /// A child pinned to the safe area. The system then lays the host out for every frame in which a sidebar moves
    /// over the grid; a change of the safe area alone reaches no layout pass.
    private let safeAreaMarker = NSView()
    /// True while a sidebar that moves over the grid drives the resize presentation through `layout()`.
    private(set) var followsSidebar = false
    /// Display ticks since the last layout pass in which the sidebar moved.
    private var ticksSinceSidebarMoved = 0
    /// A sidebar that moved during a zoom; the grid takes its edge when the zoom has ended.
    private var sidebarMoveWaits = false
    /// The presentation settles after this many display ticks without a move. A busy Mac moves the sidebar only on
    /// every second tick, and a stalled main thread holds back layout and ticks alike, so no deadline is needed.
    nonisolated static let quietTicksBeforeSidebarSettle = 4

    private var liveScrollInputActive = false
    private var marqueeInputActive = false
    /// The transient month and year label; installed by the production grid only.
    private(set) var scrollDateLabel: MetalGridScrollDateLabelPresenter?
    /// Above zero while the host moves the clip itself through `scrollClip(toY:)`.
    private var programmaticScrollDepth = 0
    /// Above zero while a navigation command moves the clip: the date scrubber, a photo jump or the newest command.
    private var scrollDateLabelJumpDepth = 0
    /// Above zero while layout or a content-size change moves the clip.
    private var scrollDateLabelLayoutDepth = 0
    private var reportedFeedInteractionActive = false
    /// This host's identity in the shared feed's interaction aggregate (one owner per grid host).
    private let interactionOwner = ThumbnailInteractionOwner()
    init?(
        device: MTLDevice, dataSource: MetalGridDataSource, budget: MetalGridBudget = .default,
        gridProfile: GridLevelProfile,
        fillOrder: GridFillOrder = .newestBottomTrailing
    ) {
        guard
            let coordinator = MetalGridCoordinator(
                device: device, dataSource: dataSource, budget: budget,
                gridProfile: gridProfile, fillOrder: fillOrder,
                memoryGovernor: .shared)
        else { return nil }
        self.coordinator = coordinator
        self.metalView = MetalGridView(frame: .zero, device: device)
        self.fillOrder = fillOrder
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        wantsLayer = true
        installImageAvailabilityCallback(on: dataSource)
        setUp()
        updateGridAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    /// Decline events under the translucent sidebar and under the translucent toolbar. The grid renders beneath
    /// both, but a click there belongs to the sidebar or the window chrome: it must never select or drag the photo
    /// underneath. Coordinates inside the visible grid remain unchanged, preserving click-to-photo routing and the
    /// pinch anchor.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if Self.declinesEvent(
            atX: point.x, distanceFromTop: isFlipped ? local.y : bounds.height - local.y,
            leadingInset: coordinator.sidebarObstructionInset, topInset: topBarInset)
        {
            return nil
        }
        return super.hitTest(point)
    }

    /// Whether an event at this position lies under the sidebar (`leadingInset`, in the superview's x) or under the
    /// toolbar (`topInset`, measured from the top edge).
    static func declinesEvent(
        atX x: CGFloat, distanceFromTop: CGFloat, leadingInset: CGFloat, topInset: CGFloat
    ) -> Bool {
        (leadingInset > 0 && x < leadingInset) || (topInset > 0 && distanceFromTop < topInset)
    }

    private func setUp() {
        // The shared frame pump owns invalidation and drawable retries; AppKit supplies the display tick.
        metalView.frame = bounds
        metalView.autoresizingMask = [.width, .height]
        metalView.colorPixelFormat = .bgra8Unorm
        metalView.framebufferOnly = true
        metalView.isPaused = true
        metalView.enableSetNeedsDisplay = false
        metalView.delegate = coordinator
        addSubview(metalView)
        safeAreaMarker.translatesAutoresizingMaskIntoConstraints = false
        addSubview(safeAreaMarker)
        NSLayoutConstraint.activate([
            safeAreaMarker.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            safeAreaMarker.topAnchor.constraint(equalTo: topAnchor),
            safeAreaMarker.widthAnchor.constraint(equalToConstant: 0),
            safeAreaMarker.heightAnchor.constraint(equalToConstant: 0),
        ])

        // Scroll view (front): fully transparent so the Metal view shows through.
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        // Keep the clip origin at zero. The grid owns its leading obstruction inset and top frost overlay;
        // automatic safe-area content insets would apply that obstruction twice.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true

        spacer.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        scrollView.documentView = spacer
        addSubview(scrollView, positioned: .above, relativeTo: metalView)
        marqueeView.isHidden = true
        spacer.addSubview(marqueeView)  // drawn over the photos (the spacer is the front, transparent document)

        coordinator.clipView = scrollView.contentView
        coordinator.metalView = metalView
        coordinator.onRequestRedraw = { [weak self] in self?.requestFrame() }
        coordinator.normalLevelLeadingGap = Self.normalLevelLeadingGap
        coordinator.onContentSizeChange = { [weak self] size in
            // Freeze content size while a window edge or a sidebar changes the width.
            guard let self, !self.coordinator.presentationResizeActive else { return }
            self.applyContentSize(size)
        }

        spacer.blocksPhotoActions = { [weak coordinator] in coordinator?.blocksPhotoPress() ?? true }
        spacer.onClick = { [weak self] point, clickCount, modifiers in
            guard let self else { return }
            // Convert render coordinates to layout coordinates.
            self.onCellClick?(
                CGPoint(x: point.x - self.coordinator.leadingObstructionInset, y: point.y), clickCount, modifiers)
        }
        spacer.onMarqueeBegan = { [weak self] mods in
            guard let self else { return }
            self.marqueeInputActive = true
            self.updateFeedInteractionState()
            self.marqueeView.isHidden = false
            self.onMarqueeBegan?(mods)
        }
        spacer.onMarqueeChanged = { [weak self] rawRect in
            guard let self else { return }
            self.marqueeView.frame = rawRect
            self.marqueeView.needsDisplay = true
            let inset = self.coordinator.leadingObstructionInset
            self.onMarqueeChanged?(rawRect.offsetBy(dx: -inset, dy: 0))
        }
        spacer.onMarqueeEnded = { [weak self] in
            guard let self else { return }
            self.marqueeInputActive = false
            self.updateFeedInteractionState()
            self.marqueeView.isHidden = true
            self.onMarqueeEnded?()
        }
        spacer.onDragThresholdArbiter = { [weak self] event, spacerPoint in
            guard let self, let onDragOut = self.onDragOutThreshold else { return false }
            // Same render-to-layout conversion as `onClick` (sidebar + gap offset).
            let contentPoint = CGPoint(
                x: spacerPoint.x - self.coordinator.leadingObstructionInset, y: spacerPoint.y)
            return onDragOut(event, contentPoint)
        }
        spacer.onMagnify = { [weak self] event in self?.handleMagnify(event) }
        coordinator.onZoomSettled = { [weak self] in self?.zoomDidSettle() }
        // A trackpad can send the pan accompanying a pinch to either scroll surface.
        let block: (NSEvent) -> Bool = { [weak self] event in
            guard let self else { return false }
            if isScrollBlocking { return true }
            if event.momentumPhase != [] { return coordinator.isZoomActive || coordinator.blocksPinchMomentum() }
            if coordinator.isZoomActive || event.phase.contains(.began) { coordinator.endZoom() }
            return false
        }
        spacer.shouldBlockScroll = block
        scrollView.shouldBlockScroll = block

        // Redraw on EVERY scroll (incl. momentum / rubber-band) - the scroll itself paces the renderer.
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
        // A user-initiated live scroll detaches the "stick to bottom" pin.
        NotificationCenter.default.addObserver(
            self, selector: #selector(userWillScroll),
            name: NSScrollView.willStartLiveScrollNotification, object: scrollView
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(userDidEndScroll),
            name: NSScrollView.didEndLiveScrollNotification, object: scrollView
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateGridAppearance),
            name: NSColor.systemColorsDidChangeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityDisplayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @objc private func accessibilityDisplayOptionsChanged() {
        coordinator.setPlaceholderReduceMotion(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        scrollDateLabel?.setReduceMotion(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        updateGridAppearance()
    }

    private func detachBottomPin() {
        stickToBottom = false
        if stickToBottomBeforeAccessory != nil { stickToBottomBeforeAccessory = false }
    }

    @objc private func userWillScroll() {
        if coordinator.isZoomActive, coordinator.pinchScrollOrigin() == nil { coordinator.endZoom() }
        detachBottomPin()
        coordinator.beginPlaceholderScroll()
        liveScrollInputActive = true
        updateFeedInteractionState()
    }

    @objc private func userDidEndScroll() {
        liveScrollInputActive = false
        endPlaceholderScroll()
        updateFeedInteractionState()
    }

    private func endPlaceholderScroll() {
        coordinator.endPlaceholderScroll(
            isVisible: framePump.isActive && window?.occlusionState.contains(.visible) == true)
    }

    /// A user-initiated live resize detaches the bottom pin so viewport anchoring can rebase the camera.
    /// Initial layout keeps the one-shot newest policy. The observer is wired in `viewDidMoveToWindow`.
    @objc private func windowWillLiveResize() {
        settleSidebarPresentation()
        coordinator.endZoom()
        stickToBottom = false
        scrollDateLabel?.updateHost(scrollDateLabelHostState(liveResizing: true))
        liveResizeStartFrame = viewportScreenFrame()
        // ARM the synchronized present for the whole gesture: the renderer then commits, waits until
        // scheduled and presents inside the window's CATransaction (see `MetalGridRenderer.present`).
        // Without this the async present races the layer resize - the previous frame gets stretched to the
        // new size for a beat every tick, which reads as jitter/shimmer while dragging the window edge.
        metalView.presentsWithTransaction = true
        coordinator.liveResizeChanged?(true)
        guard coordinator.canPresentResize else { return }
        coordinator.beginPresentationResize()
    }

    /// Ends a live resize by resolving the final layout and rebasing the scroll once. A resize that did not start
    /// a presentation only clears the synchronized-present flag.
    @objc private func windowDidEndLiveResize() {
        defer {
            updateScrollDateLabelGate()
            needsLayout = true  // takes a sidebar edge that a resize without a presentation left behind
        }
        metalView.presentsWithTransaction = false  // back to the cheaper async present once settled
        coordinator.liveResizeChanged?(false)
        guard coordinator.presentationResizeActive else {
            liveResizeStartFrame = .zero
            return
        }
        coordinator.sidebarObstructionInset = coordinator.presentationSidebarInset
        // Width and corner changes scale the fixed-column grid and settle at the resize anchor. A pure vertical
        // change keeps the live counter-scrolled position and settles without animation.
        let widthChanged = abs(viewportScreenFrame().width - liveResizeStartFrame.width) > 0.5
        let finalScrollY =
            widthChanged
            ? coordinator.windowResizeReleaseScrollY()
            : coordinator.presentationStartScrollY - coordinator.presentationVerticalShift
        settlePresentation(atScrollY: finalScrollY)
        lastViewportScreenFrame = viewportScreenFrame()
        liveResizeStartFrame = .zero
        requestFrame()
    }

    /// Ends the resize presentation on the settled layout of the current width, with the anchored photo in place.
    private func settlePresentation(atScrollY finalScrollY: CGFloat) {
        coordinator.endZoom(.layoutChanged)
        stickToBottom = false
        applyContentSize(coordinator.contentSize())
        let settledY = clampedScrollY(finalScrollY)
        coordinator.endPresentationResize()
        if abs(settledY - scrollView.contentView.bounds.origin.y) > 0.5 { scrollClip(toY: settledY) }
    }

    // MARK: - Level change

    /// A trackpad pinch moves the level of the grid. The photo under the pointer keeps its place, and the
    /// release settles on a level. A grid without a photo to hold stays as it is.
    private func handleMagnify(_ event: NSEvent) {
        switch event.phase {
        case .began:
            guard !spacer.hasPendingPress else { return }
            settleSidebarPresentation()  // the pinch starts from one committed geometry
            guard coordinator.beginZoom(holding: pointerViewportPoint(for: event), trigger: .pinch) else { return }
            detachBottomPin()
            onViewportChanged?()
            updateFeedInteractionState()
            updateScrollDateLabelGate()
        case .changed, .mayBegin:
            coordinator.magnify(by: event.magnification)
        case .ended, .cancelled:
            guard coordinator.pinchActive else { return }
            if event.phase == .ended, event.magnification != 0 { coordinator.magnify(by: event.magnification) }
            let previousLevel = coordinator.level
            if let scrollY = coordinator.releaseZoom(cancelled: event.phase == .cancelled) {
                applyCommittedZoomScroll(scrollY)
            }
            updateFeedInteractionState()
            commitLevelToBinding(previousLevel: previousLevel)  // sync the SwiftUI level binding (+ arm echo guard)
            requestFrame()
        default:
            break
        }
    }

    /// The pointer of a gesture event in the viewport (fresh, not the stale last mouse-moved position). A
    /// pointer outside the grid gives the centre of the grid.
    private func pointerViewportPoint(for event: NSEvent) -> CGPoint {
        let raw = spacer.convert(event.locationInWindow, from: nil)
        let clip = scrollView.contentView.bounds
        let point = CGPoint(x: raw.x, y: raw.y - clip.origin.y)
        let inset = coordinator.leadingObstructionInset  // sidebar + (normal-level) gap
        if point.y >= 0, point.y <= clip.height, point.x >= inset, point.x <= bounds.width { return point }
        return gridCentre
    }

    /// The centre of the unobscured grid in the viewport.
    private var gridCentre: CGPoint {
        let inset = coordinator.leadingObstructionInset
        return CGPoint(x: inset + max(1, bounds.width - inset) / 2, y: scrollView.contentView.bounds.height / 2)
    }

    /// Toolbar command entry point. Start the level change immediately, then mirror its committed level back
    /// to SwiftUI; waiting for an updateNSView round-trip could expose a settled target frame before the
    /// motion started.
    func performDiscreteZoom(to target: Int) {
        let previousLevel = coordinator.level
        setLevel(target)
        commitLevelToBinding(previousLevel: previousLevel)
    }

    private func zoomDidSettle() {
        updateFeedInteractionState()
        updateScrollDateLabelGate()
        needsLayout = true  // the layout pass places the month labels again
        requestFrame()
    }

    /// Reconcile a SwiftUI `level`-binding value delivered to `updateNSView` against the host's authoritative
    /// `coordinator.level`. Drives `setLevel` for a genuine external (+/- / programmatic)
    /// change; IGNORES a stale echo of a host-led pinch commit (which would otherwise re-issue a viewport-centre
    /// zoom and jump a different photo under the cursor). Pure decision in `LevelBindingReconciler`.
    func reconcileLevelBinding(_ bindingLevel: Int) {
        let action = LevelBindingReconciler.decide(
            binding: bindingLevel, hostLevel: coordinator.level, staleEcho: pendingLevelEcho)
        switch action {
        case .ignore:
            if pendingLevelEcho != nil, bindingLevel != coordinator.level {  // a suppressed post-commit echo
                GridLevelSyncLog.decision(
                    binding: bindingLevel, hostLevel: coordinator.level, staleEcho: pendingLevelEcho,
                    action: "suppressStaleEcho")
            }
        case .clearLatch:
            pendingLevelEcho = nil
        case .reDrive(let target):
            pendingLevelEcho = nil
            GridLevelSyncLog.decision(
                binding: bindingLevel, hostLevel: coordinator.level, staleEcho: nil, action: "reDrive")
            setLevel(target)
        }
    }

    /// Push the settled level to the SwiftUI `level` binding AND arm the stale-echo guard, so a not-yet-
    /// propagated pre-commit binding value cannot re-issue a viewport-centre zoom. The guard is armed only when
    /// the commit actually changed the level - a no-op commit can produce no echo, and arming it would wrongly
    /// swallow the next genuine external change. Call at every host-led commit, in place of `onZoomCommit`.
    private func commitLevelToBinding(previousLevel: Int) {
        if coordinator.level != previousLevel {
            pendingLevelEcho = previousLevel
            TimelineGridLevelPreference.save(coordinator.level, profileID: coordinator.gridProfileID, in: levelDefaults)
        }
        onZoomCommit?(coordinator.level)
    }

    /// The largest valid clip origin: the content height minus the visible height.
    private var maxScrollY: CGFloat { max(0, spacer.frame.height - scrollView.contentView.bounds.height) }

    /// `y` clamped into the content.
    private func clampedScrollY(_ y: CGFloat) -> CGFloat { min(max(0, y), maxScrollY) }

    /// Moves the clip view to `y` and tells the scroll view, so its scroller follows.
    private func scrollClip(toY y: CGFloat) {
        programmaticScrollDepth += 1
        defer { programmaticScrollDepth -= 1 }
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// Applies the scroll offset of the level that a level change settles on. After a pinch it stays the scroll
    /// lock while the motion runs.
    private func applyCommittedZoomScroll(_ scrollY: CGFloat) {
        lastViewportScreenFrame = viewportScreenFrame()
        let content = coordinator.contentSize()
        let legalY = min(max(0, scrollY), max(0, content.height - scrollView.contentView.bounds.height))
        applyContentSize(content)
        scrollClip(toY: legalY)
    }

    private func pinToBottom() {
        scrollClip(toY: maxScrollY)
    }

    deinit {
        // The callback captures this host weakly. Deinit cannot synchronously mutate the main-actor
        // data-source property, and the weak capture makes the orphaned callback a no-op until replacement.
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private var isScrollBlocking: Bool { followsSidebar || coordinator.pinchScrollOrigin() != nil }

    @objc private func scrolled() {
        // AppKit can move the clip even when the concurrent scroll event was swallowed.
        if let locked = coordinator.pinchScrollOrigin() {
            let cur = scrollView.contentView.bounds.origin
            if abs(cur.x - locked.x) > 0.5 || abs(cur.y - locked.y) > 0.5 {
                scrollView.contentView.scroll(to: locked)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        } else if coordinator.isZoomActive {
            // Native navigation can move the clip without a wheel event or a live scroll.
            let movement = scrollDateLabelMovement
            if !movement.isHostDriven && !movement.isLayout { coordinator.endZoom() }
        }
        requestFrame()
        forwardScrollToDateLabel()
        onViewportChanged?()
    }

    private func installImageAvailabilityCallback(on source: MetalGridDataSource) {
        if wiredImageAvailabilitySource !== source {
            wiredImageAvailabilitySource?.onImagesAvailable = nil
            wiredImageAvailabilitySource = source
        }
        source.onImagesAvailable = { [weak self] in
            self?.requestFrame()
        }
    }

    private func updateFeedInteractionState() {
        let active = liveScrollInputActive || coordinator.pinchActive || marqueeInputActive
        guard active != reportedFeedInteractionActive else { return }
        reportedFeedInteractionActive = active
        coordinator.setUserInteractionActive(active, owner: interactionOwner)
    }

    private func ensureDisplayLink() {
        guard window != nil, streamingTick == nil else { return }
        let dl = displayLink(target: self, selector: #selector(step))
        dl.isPaused = true
        dl.add(to: .main, forMode: .common)
        streamingTick = dl
    }

    private func requestFrame() {
        framePump.invalidate()
        wakeDisplayLink()
    }

    private func wakeDisplayLink() {
        guard window != nil, framePump.isActive else { return }
        ensureDisplayLink()
        streamingTick?.isPaused = false
    }

    private func displayLinkHasActiveWork() -> Bool {
        framePump.shouldTick
            || topAccessory.isMoving
            || followsSidebar
            || sidebarMoveWaits
            || coordinator.zoomIsAnimating
            || coordinator.hasPendingVisibleThumbnails
    }

    private func updateDisplayLinkIdleState() {
        streamingTick?.isPaused = !framePump.isActive || !displayLinkHasActiveWork()
    }

    func updateFillOrder(_ newFillOrder: GridFillOrder) {
        guard fillOrder != newFillOrder else { return }
        fillOrder = newFillOrder
        coordinator.setFillOrder(newFillOrder)
        applyContentSize(coordinator.contentSize())
        requestFrame()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateGridAppearance()
    }

    @objc private func updateGridAppearance() {
        let appearance = effectiveAppearance
        let (surface, dark) = ProtonColor.libraryAppearance(appearance)
        layer?.backgroundColor = surface.cgColor
        metalView.clearColor = MetalGridGlyphColor(surface).clearColor
        appearance.performAsCurrentDrawingAppearance {
            coordinator.updateAppearance(
                clearColor: metalView.clearColor, dark: dark,
                highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                accent: MetalGridAccent(MetalGridGlyphColor(.controlAccentColor)))
        }
    }

    // Visibility activates the shared pump; attaching to an initially hidden window alone cannot draw.
    // Invalidate the link on detachment to release its retained target.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A manual window resize detaches the bottom-pin (so the camera rebase runs even on a fresh-open grid).
        NotificationCenter.default.removeObserver(self, name: NSWindow.willStartLiveResizeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEndLiveResizeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowWillLiveResize),
                name: NSWindow.willStartLiveResizeNotification, object: window)
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidEndLiveResize),
                name: NSWindow.didEndLiveResizeNotification, object: window)
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowVisibilityChanged),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        updateWindowActivity()
        if window != nil {
            ensureDisplayLink()
            requestFrame()
        } else {
            coordinator.presentationSuspended()
            liveScrollInputActive = false
            marqueeInputActive = false
            updateFeedInteractionState()
            streamingTick?.invalidate()
            streamingTick = nil
            coordinator.retireLocalDemand()
        }
    }

    private func updateWindowActivity() {
        framePump.setActive(window?.occlusionState.contains(.visible) == true)
        updateScrollDateLabelGate()
        if !framePump.isActive { coordinator.endZoom() }
    }

    @objc private func windowVisibilityChanged() {
        let wasActive = framePump.isActive
        updateWindowActivity()
        if framePump.isActive { requestFrame() }
        if wasActive, !framePump.isActive {
            coordinator.presentationSuspended()
            coordinator.retireLocalDemand()
        }
        updateDisplayLinkIdleState()
    }

    @objc func step() {
        guard framePump.isActive else {
            updateDisplayLinkIdleState()
            return
        }
        // A zoom, a pinch or a moving sidebar can start without a clip change; a visible label leaves at once.
        if scrollDateLabel?.isShown == true { updateScrollDateLabelGate() }
        if topAccessory.isMoving { applyTopAccessoryClearance(topAccessory.advance(to: CACurrentMediaTime())) }
        advanceSidebarPresentation()
        if coordinator.zoomIsAnimating { requestFrame() }
        if coordinator.hasPendingVisibleThumbnails { requestFrame() }
        if framePump.beginTick() {
            metalView.draw()
            framePump.completeTick(coordinator.lastRenderOutcome)
        }
        updateDisplayLinkIdleState()
    }

    /// Counts the display ticks in which the sidebar rests and settles the presentation after
    /// `quietTicksBeforeSidebarSettle` of them. A sidebar that moved during a zoom gets its layout pass now.
    private func advanceSidebarPresentation() {
        if sidebarMoveWaits, coordinator.canPresentResize {
            sidebarMoveWaits = false
            needsLayout = true
        }
        guard followsSidebar else { return }
        ticksSinceSidebarMoved += 1
        if ticksSinceSidebarMoved >= Self.quietTicksBeforeSidebarSettle { settleSidebarPresentation() }
    }

    /// Shows a sidebar that moves over the grid, frame by frame, and returns true when it drew this layout pass.
    ///
    /// The system reports the sidebar as the leading safe area and lays the host out for each of its frames. The grid
    /// shows the settled layout of each width through the resize presentation, as for a moving window edge. Read the
    /// safe area only here: between layout passes the property can run ahead of what is laid out.
    private func followSidebarEdge() -> Bool {
        // A drag of the sidebar's edge counts as a live resize of this view too, so only the window's own counts here.
        guard liveResizeStartFrame == .zero else { return false }
        let sidebar = safeAreaInsets.left
        if !followsSidebar {
            guard abs(sidebar - coordinator.sidebarObstructionInset) > 0.5 else { return false }
            guard coordinator.canPresentResize else {
                sidebarMoveWaits = true
                wakeDisplayLink()
                return false
            }
            if window != nil, lastViewportScreenFrame != .zero { coordinator.beginPresentationResize() }
            guard coordinator.presentationResizeActive else {
                // No settled frame to start from (first layout, no window): take the edge at once.
                coordinator.sidebarObstructionInset = sidebar
                return false
            }
            followsSidebar = true
            // Present inside the layout transaction, so the grid and the sidebar reach the screen together.
            metalView.presentsWithTransaction = true
            wakeDisplayLink()
        }
        if abs(sidebar - coordinator.presentationSidebarInset) > 0.01 { ticksSinceSidebarMoved = 0 }
        coordinator.presentationSidebarInset = sidebar
        if fillOrder == .library { _ = coordinator.updatePresentationHeight() }
        metalView.draw()
        return true
    }

    /// Ends a sidebar presentation on the settled layout beside the sidebar's edge. The last presented frame already
    /// shows that layout, and the anchored photo keeps its place.
    func settleSidebarPresentation() {
        guard followsSidebar else { return }
        followsSidebar = false
        ticksSinceSidebarMoved = 0
        metalView.presentsWithTransaction = false
        coordinator.sidebarObstructionInset = coordinator.presentationSidebarInset
        settlePresentation(atScrollY: coordinator.windowResizeReleaseScrollY())
        lastViewportScreenFrame = viewportScreenFrame()
        updateScrollDateLabelGate()
        requestFrame()
    }

    override func layout() {
        super.layout()
        scrollDateLabelLayoutDepth += 1
        defer {
            scrollDateLabelLayoutDepth -= 1
            scrollDateLabel?.scrollersReflected()
        }
        metalView.frame = bounds
        if followSidebarEdge() { return }
        let newFrame = viewportScreenFrame()
        let old = lastViewportScreenFrame
        // Keep the native document size frozen until release.
        if coordinator.presentationResizeActive, liveResizeStartFrame != .zero {
            coordinator.presentationSidebarInset = safeAreaInsets.left  // a sidebar can still be on its way
            // The presentation scales horizontally and slides vertically. Present synchronously during live
            // resize so the frame follows the window border. The vertical counter-scroll applies only to a height-only drag, where the tiles
            // keep their size. A corner drag also changes width, so the tiles scale and the resize anchor (centre /
            // bottom) already handles the vertical position; adding the slide on top double-counts and snaps back on
            // release (the corner jump). So gate it off whenever the width is changing.
            let widthChanging = abs(newFrame.width - liveResizeStartFrame.width) > 0.5
            let height = fillOrder == .library ? coordinator.updatePresentationHeight() : spacer.frame.height
            coordinator.presentationVerticalShift =
                widthChanging
                ? 0 : verticalCounterScroll(start: liveResizeStartFrame, current: newFrame, height: height)
            metalView.draw()
            lastViewportScreenFrame = newFrame
            return
        }
        if old != .zero, viewportGeometryChanged(old, newFrame) {
            rebaseForResize(oldFrame: old, newFrame: newFrame)  // a window or sidebar change outside a presentation
        } else {
            applyContentSize(coordinator.contentSize())  // first layout / move-only (no size change)
        }
        lastViewportScreenFrame = newFrame
    }

    /// The vertical counter-scroll (viewport pixels, y-down) for a window vertical resize: the dragging edge clips
    /// the grid, and the OPPOSITE edge gives up a fraction `f` of the height change - Apple's shared-loss slide
    /// (the grid drifts toward the dragging edge instead of the dragging edge guillotining it). 0 when the height
    /// did not change (pure-horizontal). `f` ≈ ⅓ (the opposite edge's share; tunable).
    private func verticalCounterScroll(start: NSRect, current: NSRect, height: CGFloat) -> CGFloat {
        let dH = start.height - current.height  // shrink positive (screen y-up height == viewport height)
        guard abs(dH) > 0.5 else { return 0 }
        // A bottom-edge drag keeps maxY fixed. A top-edge drag keeps minY fixed.
        let topEdgeDrag = abs(current.maxY - start.maxY) > abs(current.minY - start.minY)
        let rawShift = MetalGridCoordinator.verticalCounterScrollShift(
            dH: dH, topEdgeDrag: topEdgeDrag, fraction: 1.0 / 3.0)
        // Clamp to the content bounds: at the very top/bottom of the library the dragging edge CANNOT pull empty
        // space into view, so the reveal redirects to the opposite edge - the effective scroll clamps to
        // [0, maxScroll] at the NEW height. (At the bottom, growing pins the last row and reveals older rows at the
        // top instead of opening a void below; symmetric at the top.)
        let startScrollY = coordinator.presentationStartScrollY
        let maxScroll = max(0, height - current.height)
        let clampedScroll = min(max(0, startScrollY - rawShift), maxScroll)
        return startScrollY - clampedScroll
    }

    /// The grid layout viewport's frame in screen coordinates (y-up): `maxY` = top edge, `minY` = bottom edge. The
    /// MTKView renders full-width under the sidebar, but the engine's settled layout is only the unobscured
    /// width to the right of `coordinator.leadingObstructionInset`. Resize rebase must therefore use this
    /// layout-space frame, never the full render frame, or the sidebar animation changes slotSide without a
    /// coherent scroll rebase. Falls back to local bounds before the view has a window.
    private func viewportScreenFrame() -> NSRect {
        let full: NSRect
        if let window {
            full = window.convertToScreen(convert(bounds, to: nil))
        } else {
            full = bounds
        }
        let inset = coordinator.leadingObstructionInset
        return NSRect(x: full.minX + inset, y: full.minY, width: max(1, full.width - inset), height: full.height)
    }

    private func viewportGeometryChanged(_ old: NSRect, _ new: NSRect) -> Bool {
        abs(old.width - new.width) > 0.5 || abs(old.height - new.height) > 0.5
    }

    /// Recompute content size after a window or sidebar resize and rebase the scroll through the engine.
    /// The stationary edge holds the anchor, and the moving edge clips or reveals content. Bottom-pinned
    /// views remain pinned.
    private func rebaseForResize(oldFrame: NSRect, newFrame: NSRect) {
        coordinator.endZoom()
        let placingInitial = pendingInitialViewport != .preserve
        let oldScrollY = scrollView.contentView.bounds.origin.y
        // At or beyond the newest edge, pin to the new content bottom. This avoids resolving an anchor in
        // trailing empty space after a pinch and prevents a jump into older content.
        let oldMaxScroll = max(0, spacer.frame.height - scrollView.contentView.bounds.height)
        let atOrBelowBottom = stickToBottom || oldScrollY >= oldMaxScroll - 2
        let result = coordinator.rebaseForViewportChange(
            oldFrame: oldFrame, newFrame: newFrame,
            oldScrollY: oldScrollY, wasBottomPinned: atOrBelowBottom)
        applyContentSize(coordinator.contentSize())  // new content height (new width); consumes a pending policy
        if placingInitial, pendingInitialViewport == .preserve { return }  // Keep the initial placement.
        guard !stickToBottom, let r = result else { return }  // Sticky placement is already bottom-pinned.
        let maxY = max(0, spacer.frame.height - scrollView.contentView.bounds.height)
        let y = min(max(0, r.newScrollY), maxY)
        if abs(y - oldScrollY) > 0.5 {  // skip a no-op scroll (e.g. top-anchored width change)
            scrollClip(toY: y)
        }
        requestFrame()  // first frame after resize uses the rebased scrollY
    }

    /// Set the document spacer to the current content height (width tracks the clip, no h-scroll). This is also
    /// the single consume point for a pending `.newest` initial-viewport policy. Placement waits until the
    /// spacer frame and layout geometry are valid.
    private func applyContentSize(_ size: CGSize) {
        scrollDateLabelLayoutDepth += 1
        defer { scrollDateLabelLayoutDepth -= 1 }
        let width = scrollView.contentView.bounds.width
        // If geometry is not valid, install nothing and leave the pending policy unchanged.
        guard width > 1, size.height > 0 else { return }
        let newFrame = NSRect(x: 0, y: 0, width: width, height: size.height)
        if spacer.frame != newFrame { spacer.frame = newFrame }  // spacer/document frame installed first
        let clipH = scrollView.contentView.bounds.height
        if pendingInitialViewport != .preserve, window != nil, clipH > 0 {
            // Consume the one-shot placement against the now-valid geometry (real window, real content + clip
            // height). After this the policy is cleared and bottom-pinning stays off.
            placeForInitialViewport(pendingInitialViewport, clipHeight: clipH)
            pendingInitialViewport = .preserve
        } else if stickToBottom {
            pinToBottom()  // launch / sticky open: stay at newest (bottom) until the user scrolls
        }
        requestFrame()
        onViewportChanged?()
    }

    /// Consume a pending initial-viewport policy once at the newest end (`.newest`) or at a remembered photo
    /// anchor (`.restore`). This does not re-arm bottom-pinning, so the user's first manual scroll is honoured
    /// and never pulled back. `.restore` re-resolves the anchored photo's position in the current layout (so it
    /// is exact across any zoom/width/phase change while away); if that photo is gone (e.g. trashed meanwhile) it
    /// falls back to the newest end.
    private func placeForInitialViewport(_ policy: GridInitialViewport, clipHeight: CGFloat) {
        let maxY = max(0, spacer.frame.height - clipHeight)
        let targetY: CGFloat
        switch policy {
        case .newest:
            targetY = maxY
        case .oldest:
            targetY = 0
        case .restore(let anchor):
            if let index = coordinator.flatIndex(forUID: anchor.itemID),
                let rect = coordinator.cellContentRect(forFlatIndex: index)
            {
                targetY = min(max(0, rect.minY - anchor.topOffset), maxY)
            } else {
                targetY = maxY  // If the anchor is gone, use the newest edge.
            }
        case .preserve:
            return
        }
        detachBottomPin()
        coordinator.endZoom(.layoutChanged)
        scrollClip(toY: targetY)
    }

    /// Arm a one-shot initial-viewport policy: reset to the canonical bottom-right phase (so the content height
    /// matches what a remembered offset was captured against) and mark the policy pending. The actual placement
    /// is deferred to `applyContentSize` (called below and on every subsequent layout) once the geometry is
    /// valid - never an immediate scroll. Used for sidebar route switches and for a freshly (re)created host.
    func requestInitialViewport(_ policy: GridInitialViewport) {
        guard policy != .preserve else { return }
        pendingInitialViewport = policy
        coordinator.resetForNavigation()
        applyContentSize(coordinator.contentSize())  // consume now if geometry is valid; else it stays pending
    }

    /// Returns a layout-independent anchor for restoring the current route.
    func currentScrollAnchor() -> GridScrollAnchor<PhotoUID>? {
        let originY = scrollView.contentView.bounds.origin.y
        guard
            let top = GridScrollAnchorPolicy.anchor(
                among: coordinator.visibleCells(), visibleTop: originY + topBarInset,
                visibleBottom: originY + scrollView.contentView.bounds.height, frame: \.rect),
            let uid = coordinator.uid(atFlatIndex: top.flatIndex)
        else { return nil }
        return GridScrollAnchor(itemID: uid, topOffset: top.rect.minY - originY)
    }

    // MARK: - Scroll date label

    /// Adds the transient month and year label above the grid. The production grid calls it once.
    func installScrollDateLabel(_ presenter: MetalGridScrollDateLabelPresenter = MetalGridScrollDateLabelPresenter()) {
        guard scrollDateLabel == nil else { return }
        scrollDateLabel = presenter
        presenter.setTopInset(topBarInset)
        presenter.attach(to: self, scrollView: scrollView)
        // AppKit moves the knob after the clip's bounds notification, when the scroll view reflects the clip.
        scrollView.onScrollersReflected = { [weak presenter] in presenter?.scrollersReflected() }
        updateScrollDateLabelGate()
    }

    /// Turns the label on for chronological content and off for loading, pending or relevance-ordered results.
    func setScrollDateLabelEnabled(_ enabled: Bool) {
        guard let scrollDateLabel, enabled != scrollDateLabel.isEnabled else { return }
        scrollDateLabel.setEnabled(enabled)
        coordinator.onTopVisibleIndexChange =
            enabled ? { [weak scrollDateLabel] index in scrollDateLabel?.setAnchor(flatIndex: index) } : nil
        if enabled { requestFrame() }  // The next frame reports the anchor.
    }

    /// Ends the label with the host: no frame, scroller or presentation callback reaches it afterwards.
    func retireScrollDateLabel() {
        coordinator.onTopVisibleIndexChange = nil
        scrollView.onScrollersReflected = nil
        scrollDateLabel?.retire()
    }

    /// The current clip change as the shared classifier sees it. The host's own moves win over every input flag.
    /// Layout is the host's layout, a content-size change, a live resize, or the scroll view's own tile pass, where
    /// AppKit keeps the clip inside the document after a resize without a live resize (zoom button, full screen).
    /// A live scroll (trackpad, Magic Mouse, its momentum, a scroller drag) is the person's. A classic mouse wheel
    /// starts no live scroll and AppKit animates its steps after the event, so its continuous steps count through the
    /// shared classifier's continuation rule.
    var scrollDateLabelMovement: TimelineScrollDateLabelMovement {
        let isJump = scrollDateLabelJumpDepth > 0
        return TimelineScrollDateLabelMovement.observed(
            isApplyingProgrammaticScroll: programmaticScrollDepth > 0 || isScrollBlocking,
            hostAnimationActive: false, systemJumpActive: false,
            isLayout: !isJump && (scrollDateLabelLayoutDepth > 0 || scrollView.tileDepth > 0 || inLiveResize),
            isTracking: liveScrollInputActive, isDragging: false, isDecelerating: false, isScrollAnimating: false,
            isApplyingJump: isJump)
    }

    /// The host state that decides whether the label may show at all.
    func scrollDateLabelHostState(liveResizing: Bool = false) -> TimelineScrollDateLabelHostState {
        TimelineScrollDateLabelHostState(
            hasWindow: window != nil,
            isActive: framePump.isActive,
            isBackgrounded: false,  // A hidden or occluded window stops the frame pump instead.
            isTransforming: liveResizing || inLiveResize || isScrollBlocking
                || coordinator.presentationResizeActive || coordinator.isZoomActive,
            hasItems: coordinator.totalItems > 0,
            isScrollable: maxScrollY > 0.5)
    }

    private func updateScrollDateLabelGate() {
        scrollDateLabel?.updateHost(scrollDateLabelHostState())
    }

    /// Forwards one clip change: the gate first, so a zoom or resize hides the label before the movement can count.
    private func forwardScrollToDateLabel() {
        guard let scrollDateLabel, scrollDateLabel.isEnabled else { return }
        PhotoPerformanceSignposts.grid.interval("scrollDateLabel.scroll") {
            scrollDateLabel.updateHost(scrollDateLabelHostState())
            scrollDateLabel.viewportMoved(scrollDateLabelMovement, offsetY: scrollView.contentView.bounds.origin.y)
        }
    }

    // MARK: - Public controls

    /// A level change by a button, a key or a menu command. It holds the photo at the centre of the grid. A
    /// running level change keeps its photo and only gets the new target.
    func setLevel(_ newLevel: Int) {
        guard !spacer.hasPendingPress, newLevel != coordinator.level else { return }
        let trigger: GridZoomTrigger = newLevel < coordinator.level ? .toolbarPlus : .toolbarMinus  // plus = zoom in
        // The stored level arrives before the first window layout. Keep the initial placement until then.
        if window != nil, lastViewportScreenFrame != .zero, coordinator.beginZoom(holding: gridCentre, trigger: trigger)
        {
            guard let scrollY = coordinator.stepZoom(to: newLevel) else { return }  // a pinch holds the grid
            scrollDateLabel?.hide()
            detachBottomPin()
            applyCommittedZoomScroll(scrollY)
        } else {
            coordinator.level = newLevel
            applyContentSize(coordinator.contentSize())
        }
        onViewportChanged?()
        requestFrame()
    }

    /// A photo's cell frame in window content coordinates (top-left origin), or nil if it isn't visible -
    /// used by the shared-element zoom transition (window-coordinate frame of a visible cell).
    func windowFrame(forUID uid: PhotoUID) -> CGRect? {
        guard let win = window, let contentRect = coordinator.cellContentRect(forUID: uid) else { return nil }
        let origin = scrollView.contentView.bounds.origin
        // Translate the engine-space rectangle into the rendered viewport.
        let vp = CGRect(
            x: contentRect.minX - origin.x + coordinator.leadingObstructionInset, y: contentRect.minY - origin.y,
            width: contentRect.width, height: contentRect.height)
        guard CGRect(origin: .zero, size: metalView.bounds.size).intersects(vp) else { return nil }
        // The metal view is not flipped (y-up); our viewport rect is top-left origin (y-down).
        let localYUp = CGRect(x: vp.minX, y: metalView.bounds.height - vp.maxY, width: vp.width, height: vp.height)
        let inWindow = metalView.convert(localYUp, to: nil)  // window coords, bottom-left origin
        let contentH = win.contentView?.bounds.height ?? win.frame.height
        return CGRect(x: inWindow.minX, y: contentH - inWindow.maxY, width: inWindow.width, height: inWindow.height)
    }

    /// Install a new data source. For an incremental update, pass `.preserve` to keep the current scroll
    /// position. For a sidebar route switch, pass `.newest` to arm one-shot placement consumed by
    /// `applyContentSize` after geometry is valid. It does not scroll immediately or arm sticky bottom-pinning.
    func setDataSource(
        _ source: MetalGridDataSource, initialViewport: GridInitialViewport = .preserve,
        preservingColumnPhase: Bool = false
    ) {
        installImageAvailabilityCallback(on: source)
        if initialViewport != .preserve {
            pendingInitialViewport = initialViewport
            if !preservingColumnPhase {
                coordinator.resetForNavigation()  // canonical bottom-right phase, BEFORE the size callback
            }
        }
        coordinator.setUserInteractionActive(false, owner: interactionOwner)
        let keepsLibraryPlacement =
            initialViewport == .preserve && fillOrder == .library
            && coordinator.totalItems > 0 && !source.flatUIDs.isEmpty
        if keepsLibraryPlacement, coordinator.isFitted, source.flatUIDs.count > coordinator.totalItems {
            detachBottomPin()
        }
        coordinator.setDataSource(source, preservingColumnPhase: preservingColumnPhase || keepsLibraryPlacement)
        reportedFeedInteractionActive = false
        updateFeedInteractionState()
        applyContentSize(coordinator.contentSize())  // pins to bottom when sticky / consumes a pending policy
    }

    /// Scroll to the newest (bottom) and re-arm the bottom pin. Resets the camera to the canonical bottom-right
    /// phase so the newest view always has the newest item in the corner (no trailing black at the bottom-right).
    func scrollToBottom() {
        scrollDateLabelJumpDepth += 1
        defer { scrollDateLabelJumpDepth -= 1 }
        coordinator.beginPlaceholderScroll()
        stickToBottom = true
        coordinator.resetForNavigation()
        applyContentSize(coordinator.contentSize())  // resize for the canonical phase, then pin to bottom
        endPlaceholderScroll()
    }

    /// Scroll a specific photo to vertical center (detaches the bottom pin - the user navigated to it).
    func scrollToItem(_ uid: PhotoUID) {
        scrollDateLabelJumpDepth += 1
        defer { scrollDateLabelJumpDepth -= 1 }
        detachBottomPin()
        // A jump replaces the viewport, so a closing area settles first and the photo lands in the centre.
        finishTopAccessoryMotion()
        guard let rect = coordinator.cellContentRect(forUID: uid) else { return }
        scrollWithPlaceholder(toY: rect.midY - scrollView.contentView.bounds.height / 2)
    }

    /// Scroll a flattened timeline index near the top of the viewport. This is the date-jump primitive for the
    /// overview scrubber: no SwiftUI geometry, no synthetic sections, no custom scroll physics.
    func scrollToFlatIndex(_ index: Int) {
        scrollDateLabelJumpDepth += 1
        defer { scrollDateLabelJumpDepth -= 1 }
        detachBottomPin()
        guard let rect = coordinator.cellContentRect(forFlatIndex: index) else { return }
        scrollWithPlaceholder(toY: rect.minY - 24)
        onViewportChanged?()
    }

    /// Scrolls to `y` (clamped into the content) as a programmatic jump: the coordinator treats the scroll as a
    /// placeholder scroll while it runs.
    private func scrollWithPlaceholder(toY y: CGFloat) {
        coordinator.endZoom()
        coordinator.beginPlaceholderScroll()
        scrollClip(toY: clampedScrollY(y))
        endPlaceholderScroll()
        requestFrame()
    }
}
